CREATE OR REPLACE PACKAGE xlsx_export_pkg AS
  FUNCTION table_to_xlsx (
    p_table_name IN VARCHAR2,
    p_where      IN VARCHAR2 DEFAULT NULL,
    p_order_by   IN VARCHAR2 DEFAULT NULL
  ) RETURN BLOB;

  PROCEDURE get_xlsx (
    p_table_name IN  VARCHAR2,
    p_file       OUT BLOB,
    p_where      IN  VARCHAR2 DEFAULT NULL,
    p_order_by   IN  VARCHAR2 DEFAULT NULL
  );
END xlsx_export_pkg;
/
  
  
  
CREATE OR REPLACE PACKAGE BODY xlsx_export_pkg AS

  TYPE t_entry IS RECORD (
    name  VARCHAR2(100), crc RAW(4),
    csize PLS_INTEGER, usize PLS_INTEGER, offs PLS_INTEGER);
  TYPE t_entries IS TABLE OF t_entry INDEX BY PLS_INTEGER;

  g_entries t_entries;

  FUNCTION le2 (n PLS_INTEGER) RETURN RAW IS
  BEGIN
    RETURN utl_raw.substr(utl_raw.cast_from_binary_integer(n, utl_raw.little_endian), 1, 2);
  END;

  FUNCTION le4 (n PLS_INTEGER) RETURN RAW IS
  BEGIN
    RETURN utl_raw.cast_from_binary_integer(n, utl_raw.little_endian);
  END;

  FUNCTION dos_time RETURN RAW IS
    d DATE := SYSDATE;
  BEGIN
    RETURN le2(TO_NUMBER(TO_CHAR(d,'HH24'))*2048 + TO_NUMBER(TO_CHAR(d,'MI'))*32
             + TRUNC(TO_NUMBER(TO_CHAR(d,'SS'))/2));
  END;

  FUNCTION dos_date RETURN RAW IS
    d DATE := SYSDATE;
  BEGIN
    RETURN le2((TO_NUMBER(TO_CHAR(d,'YYYY'))-1980)*512
             + TO_NUMBER(TO_CHAR(d,'MM'))*32 + TO_NUMBER(TO_CHAR(d,'DD')));
  END;

  FUNCTION str_to_blob (p_str VARCHAR2) RETURN BLOB IS
    b BLOB;
    r RAW(32767) := utl_raw.cast_to_raw(convert(p_str, 'AL32UTF8'));
  BEGIN
    dbms_lob.createtemporary(b, TRUE);
    dbms_lob.writeappend(b, utl_raw.length(r), r);
    RETURN b;
  END;

  PROCEDURE add_file (p_zip IN OUT NOCOPY BLOB, p_name VARCHAR2, p_content BLOB) IS
    c     BLOB;
    d     BLOB;
    clen  PLS_INTEGER;
    e     t_entry;
    nm    RAW(200) := utl_raw.cast_to_raw(p_name);
  BEGIN
    c    := utl_compress.lz_compress(p_content);
    clen := dbms_lob.getlength(c);
    e.name  := p_name;
    e.crc   := dbms_lob.substr(c, 4, clen - 7);
    e.usize := dbms_lob.getlength(p_content);
    e.csize := clen - 18;
    e.offs  := dbms_lob.getlength(p_zip);
    dbms_lob.createtemporary(d, TRUE);
    dbms_lob.copy(d, c, e.csize, 1, 11);
    dbms_lob.append(p_zip, utl_raw.concat(
      hextoraw('504B0304'), le2(20), le2(0), le2(8), dos_time, dos_date,
      e.crc, le4(e.csize), le4(e.usize), le2(utl_raw.length(nm)), le2(0), nm));
    dbms_lob.append(p_zip, d);
    g_entries(g_entries.COUNT + 1) := e;
    dbms_lob.freetemporary(d);
    dbms_lob.freetemporary(c);
  END;

  PROCEDURE finish_zip (p_zip IN OUT NOCOPY BLOB) IS
    cd_start PLS_INTEGER := dbms_lob.getlength(p_zip);
    cd_size  PLS_INTEGER;
    nm       RAW(200);
    e        t_entry;
  BEGIN
    FOR i IN 1 .. g_entries.COUNT LOOP
      e  := g_entries(i);
      nm := utl_raw.cast_to_raw(e.name);
      dbms_lob.append(p_zip, utl_raw.concat(
        hextoraw('504B0102'), le2(20), le2(20), le2(0), le2(8), dos_time, dos_date,
        e.crc, le4(e.csize), le4(e.usize), le2(utl_raw.length(nm)),
        le2(0), le2(0), le2(0), le2(0), le4(0), le4(e.offs), nm));
    END LOOP;
    cd_size := dbms_lob.getlength(p_zip) - cd_start;
    dbms_lob.append(p_zip, utl_raw.concat(
      hextoraw('504B0506'), le2(0), le2(0), le2(g_entries.COUNT), le2(g_entries.COUNT),
      le4(cd_size), le4(cd_start), le2(0)));
  END;

  FUNCTION col_letter (n PLS_INTEGER) RETURN VARCHAR2 IS
    x PLS_INTEGER := n;
    s VARCHAR2(10);
  BEGIN
    WHILE x > 0 LOOP
      s := CHR(65 + MOD(x - 1, 26)) || s;
      x := TRUNC((x - 1) / 26);
    END LOOP;
    RETURN s;
  END;

  FUNCTION esc (p_val VARCHAR2) RETURN VARCHAR2 IS
    v VARCHAR2(32767) := p_val;
  BEGIN
    v := REPLACE(v, '&', '&amp;');
    v := REPLACE(v, '<', '&lt;');
    v := REPLACE(v, '>', '&gt;');
    RETURN REGEXP_REPLACE(v, '[' || CHR(1) || '-' || CHR(8) || CHR(11) || CHR(12)
                             || CHR(14) || '-' || CHR(31) || ']', '');
  END;

  FUNCTION table_to_xlsx (
    p_table_name IN VARCHAR2,
    p_where      IN VARCHAR2 DEFAULT NULL,
    p_order_by   IN VARCHAR2 DEFAULT NULL
  ) RETURN BLOB IS
    l_zip    BLOB;
    l_sheet  BLOB;
    l_buf    VARCHAR2(32767);
    l_sql    VARCHAR2(32767);
    l_cur    PLS_INTEGER;
    l_cols   dbms_sql.desc_tab2;
    l_ncols  PLS_INTEGER;
    l_ignore PLS_INTEGER;
    l_row    PLS_INTEGER := 1;
    l_vc     VARCHAR2(4000);
    l_num    NUMBER;
    l_dt     DATE;
    l_ref    VARCHAR2(20);
    l_tab    VARCHAR2(128);

    PROCEDURE flush IS
      pos PLS_INTEGER := 1;
      len PLS_INTEGER := NVL(LENGTH(l_buf), 0);
      r   RAW(32767);
    BEGIN
      WHILE pos <= len LOOP
        r := utl_raw.cast_to_raw(convert(SUBSTR(l_buf, pos, 4000), 'AL32UTF8'));
        dbms_lob.writeappend(l_sheet, utl_raw.length(r), r);
        pos := pos + 4000;
      END LOOP;
      l_buf := NULL;
    END;

    PROCEDURE put (p_txt VARCHAR2) IS
    BEGIN
      IF NVL(LENGTH(l_buf), 0) + LENGTH(p_txt) > 20000 THEN flush; END IF;
      l_buf := l_buf || p_txt;
    END;
  BEGIN
    g_entries.DELETE;
    l_tab := dbms_assert.sql_object_name(p_table_name);
    l_sql := 'SELECT * FROM ' || l_tab;
    IF p_where IS NOT NULL    THEN l_sql := l_sql || ' WHERE '    || p_where;    END IF;
    IF p_order_by IS NOT NULL THEN l_sql := l_sql || ' ORDER BY ' || p_order_by; END IF;

    l_cur := dbms_sql.open_cursor;
    dbms_sql.parse(l_cur, l_sql, dbms_sql.native);
    dbms_sql.describe_columns2(l_cur, l_ncols, l_cols);

    FOR i IN 1 .. l_ncols LOOP
      CASE
        WHEN l_cols(i).col_type = 2 THEN dbms_sql.define_column(l_cur, i, l_num);
        WHEN l_cols(i).col_type IN (12, 180, 181, 231) THEN dbms_sql.define_column(l_cur, i, l_dt);
        ELSE dbms_sql.define_column(l_cur, i, l_vc, 4000);
      END CASE;
    END LOOP;

    dbms_lob.createtemporary(l_sheet, TRUE);
    put('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      || '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
      || '<sheetViews><sheetView workbookViewId="0"><pane ySplit="1" topLeftCell="A2" '
      || 'activePane="bottomLeft" state="frozen"/></sheetView></sheetViews><sheetData>');

    put('<row r="1">');
    FOR i IN 1 .. l_ncols LOOP
      put('<c r="' || col_letter(i) || '1" s="2" t="inlineStr"><is><t>'
        || esc(l_cols(i).col_name) || '</t></is></c>');
    END LOOP;
    put('</row>');

    l_ignore := dbms_sql.execute(l_cur);
    WHILE dbms_sql.fetch_rows(l_cur) > 0 LOOP
      l_row := l_row + 1;
      put('<row r="' || l_row || '">');
      FOR i IN 1 .. l_ncols LOOP
        l_ref := col_letter(i) || l_row;
        IF l_cols(i).col_type = 2 THEN
          dbms_sql.column_value(l_cur, i, l_num);
          IF l_num IS NOT NULL THEN
            put('<c r="' || l_ref || '"><v>'
              || TO_CHAR(l_num, 'TM9', 'NLS_NUMERIC_CHARACTERS=''.,''') || '</v></c>');
          END IF;
        ELSIF l_cols(i).col_type IN (12, 180, 181, 231) THEN
          dbms_sql.column_value(l_cur, i, l_dt);
          IF l_dt IS NOT NULL THEN
            put('<c r="' || l_ref || '" s="1"><v>'
              || TO_CHAR(l_dt - DATE '1899-12-30', 'TM9', 'NLS_NUMERIC_CHARACTERS=''.,''')
              || '</v></c>');
          END IF;
        ELSE
          dbms_sql.column_value(l_cur, i, l_vc);
          IF l_vc IS NOT NULL THEN
            put('<c r="' || l_ref || '" t="inlineStr"><is><t xml:space="preserve">'
              || esc(l_vc) || '</t></is></c>');
          END IF;
        END IF;
      END LOOP;
      put('</row>');
    END LOOP;
    dbms_sql.close_cursor(l_cur);

    put('</sheetData></worksheet>');
    flush;

    dbms_lob.createtemporary(l_zip, TRUE);
    add_file(l_zip, '[Content_Types].xml', str_to_blob(
      '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      || '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
      || '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
      || '<Default Extension="xml" ContentType="application/xml"/>'
      || '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
      || '<Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'
      || '<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>'
      || '</Types>'));
    add_file(l_zip, '_rels/.rels', str_to_blob(
      '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      || '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
      || '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>'
      || '</Relationships>'));
    add_file(l_zip, 'xl/workbook.xml', str_to_blob(
      '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      || '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
      || 'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">'
      || '<sheets><sheet name="' || esc(SUBSTR(REPLACE(REPLACE(p_table_name,'[',''),']',''), 1, 31))
      || '" sheetId="1" r:id="rId1"/></sheets></workbook>'));
    add_file(l_zip, 'xl/_rels/workbook.xml.rels', str_to_blob(
      '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      || '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
      || '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>'
      || '<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>'
      || '</Relationships>'));
    add_file(l_zip, 'xl/styles.xml', str_to_blob(
      '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      || '<styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">'
      || '<numFmts count="1"><numFmt numFmtId="164" formatCode="yyyy\-mm\-dd\ hh:mm:ss"/></numFmts>'
      || '<fonts count="2"><font><sz val="11"/><name val="Calibri"/></font>'
      || '<font><b/><sz val="11"/><name val="Calibri"/></font></fonts>'
      || '<fills count="2"><fill><patternFill patternType="none"/></fill>'
      || '<fill><patternFill patternType="gray125"/></fill></fills>'
      || '<borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>'
      || '<cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>'
      || '<cellXfs count="3">'
      || '<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>'
      || '<xf numFmtId="164" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1"/>'
      || '<xf numFmtId="0" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/>'
      || '</cellXfs></styleSheet>'));
    add_file(l_zip, 'xl/worksheets/sheet1.xml', l_sheet);
    finish_zip(l_zip);

    dbms_lob.freetemporary(l_sheet);
    RETURN l_zip;
  EXCEPTION
    WHEN OTHERS THEN
      IF dbms_sql.is_open(l_cur) THEN dbms_sql.close_cursor(l_cur); END IF;
      RAISE;
  END table_to_xlsx;

  PROCEDURE get_xlsx (
    p_table_name IN  VARCHAR2,
    p_file       OUT BLOB,
    p_where      IN  VARCHAR2 DEFAULT NULL,
    p_order_by   IN  VARCHAR2 DEFAULT NULL
  ) IS
  BEGIN
    p_file := table_to_xlsx(p_table_name, p_where, p_order_by);
  END get_xlsx;

END xlsx_export_pkg;
/
