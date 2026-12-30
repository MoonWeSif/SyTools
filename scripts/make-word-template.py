#!/usr/bin/env python3
"""生成转 Word 用的样式模板：SyTools/Tools/Convert/Weavon/weavon-word-template.docx。

用 Weavon 写一份空文档，再把样式换成规范的中文论文、报告格式：宋体小四、黑体标题、首行缩进、三线表、页码。
改了样式或升级 Weavon 后重新运行：python3 -I scripts/make-word-template.py
"""
import pathlib, re, subprocess, tempfile, zipfile

root = pathlib.Path(__file__).resolve().parent.parent
weavon = root / "Vendor/Weavon/weavon"
output = root / "SyTools/Tools/Convert/Weavon/weavon-word-template.docx"

# 行内代码、代码块同一个底色：代码块里的字也带行内代码的样式，两个颜色不一样会显得一块深一块浅。
MUTED, CODE = "595959", "F3F5F7"
# 正文宋体 + Times New Roman，标题黑体。Word 自带这些字体；没装 Word 的电脑会自动换成系统字体。
FONTS = '<w:rFonts w:ascii="Times New Roman" w:hAnsi="Times New Roman" w:eastAsia="宋体" w:cs="Times New Roman"/>'
HEADINGS = FONTS.replace("宋体", "黑体")
MONO = '<w:rFonts w:ascii="Consolas" w:hAnsi="Consolas" w:eastAsia="宋体" w:cs="Consolas"/>'
# 正文：小四，行距最少 20 磅（有分式、插图的行会自己变高，用固定值会被切掉）。
# 写在文档默认值里而不是「正文」样式里：表格样式才能把格子里的字改成五号、单倍行距。
BODY_LINE = 'w:line="400" w:lineRule="atLeast"'
SINGLE = 240
# 首行缩进两字（小四 12 磅 × 2）。不用按字数算的写法：列表项没法把它取消掉。
INDENT = '<w:ind w:firstLine="480"/>'


def run(size=None, color=None, bold=False, italic=False, fonts="", extra=""):
    parts = [fonts]
    if bold: parts.append("<w:b/><w:bCs/>")
    if italic: parts.append("<w:i/><w:iCs/>")
    parts.append(extra)
    if color: parts.append(f'<w:color w:val="{color}"/>')
    if size: parts.append(f'<w:sz w:val="{round(size * 2)}"/><w:szCs w:val="{round(size * 2)}"/>')
    return f"<w:rPr>{''.join(parts)}</w:rPr>"


def border(side, size, color, space=0):
    return f'<w:{side} w:val="single" w:sz="{size}" w:space="{space}" w:color="{color}"/>'


def paragraph(style, name, before=0, after=0, line=None, props="", rpr="", based="Normal", following=None, default=False):
    spacing = f'<w:spacing w:before="{before}" w:after="{after}"' + (f' w:line="{line}" w:lineRule="auto"' if line else "") + "/>"
    # 顺序按规范：keepNext、边框、底纹、间距、缩进、对齐、大纲级别。props 里用 {spacing} 标出间距的位置。
    ppr = props.replace("{spacing}", spacing) if "{spacing}" in props else props + spacing
    marker = ' w:default="1"' if default else ""
    return (f'<w:style w:type="paragraph"{marker} w:styleId="{style}"><w:name w:val="{name}"/>'
            + ("" if default else f'<w:basedOn w:val="{based}"/>') + (f'<w:next w:val="{following}"/>' if following else "")
            + f"<w:qFormat/><w:pPr>{ppr}</w:pPr>{rpr}</w:style>")


def heading(level, size, before, after, props=""):
    return paragraph(f"Heading{level}", f"heading {level}", before, after, SINGLE, following="BodyText",
                     props=f'<w:keepNext/><w:keepLines/>{{spacing}}{props}<w:outlineLvl w:val="{level - 1}"/>',
                     rpr=run(size, bold=True, fonts=HEADINGS))


CENTER = '<w:jc w:val="center"/>'
BODY = '{spacing}' + INDENT + '<w:jc w:val="both"/>'

# 数值参照国内高校本科论文的共同要求，出处见 docs/converter-design.md 17.8。
styles = {
    "Normal": '<w:style w:type="paragraph" w:default="1" w:styleId="Normal"><w:name w:val="Normal"/><w:qFormat/></w:style>',
    "BodyText": paragraph("BodyText", "Body Text", 0, 0, props=BODY),
    "FirstParagraph": paragraph("FirstParagraph", "First Paragraph", 0, 0, based="BodyText", following="BodyText"),
    # 列表项、表格里的字。
    "Compact": paragraph("Compact", "Compact", 0, 0),
    "Title": paragraph("Title", "Title", 0, 240, SINGLE, props="<w:keepNext/>{spacing}" + CENTER, rpr=run(22, bold=True, fonts=HEADINGS), following="BodyText"),
    "Subtitle": paragraph("Subtitle", "Subtitle", 0, 160, SINGLE, props="<w:keepNext/>{spacing}" + CENTER, rpr=run(15, fonts=HEADINGS), following="BodyText"),
    "Author": paragraph("Author", "Author", 0, 80, SINGLE, props="<w:keepNext/>{spacing}" + CENTER),
    "Date": paragraph("Date", "Date", 0, 240, SINGLE, props="<w:keepNext/>{spacing}" + CENTER),
    "Heading1": heading(1, 16, 360, 240, CENTER),
    "Heading2": heading(2, 14, 360, 120),
    "Heading3": heading(3, 12, 240, 120),
    "Heading4": heading(4, 12, 240, 120),
    "Heading5": heading(5, 12, 240, 120),
    "Heading6": heading(6, 12, 240, 120),
    # 引用、提示框：左右各缩进两字，行距和正文一样。不画竖线，那是网页的习惯。
    "BlockText": paragraph("BlockText", "Block Text", 120, 120,
                           props='{spacing}<w:ind w:left="480" w:right="480"/><w:jc w:val="both"/>'),
    "SourceCode": paragraph("SourceCode", "Source Code", 120, 120, 264, rpr=run(9, fonts=MONO),
                            props=f'<w:keepLines/><w:pBdr>{"".join(border(s, 4, "D9D9D9", 6) for s in ("top", "left", "bottom", "right"))}</w:pBdr>'
                                  f'<w:shd w:val="clear" w:color="auto" w:fill="{CODE}"/>{{spacing}}<w:ind w:left="120" w:right="120"/><w:jc w:val="left"/>'),
    "FootnoteText": paragraph("FootnoteText", "footnote text", 0, 0, SINGLE, rpr=run(9)),
    # 图题在图下面，表题在表上面，都是五号、居中。
    "ImageCaption": paragraph("ImageCaption", "Image Caption", 120, 240, SINGLE, props="{spacing}" + CENTER, rpr=run(10.5)),
    "TableCaption": paragraph("TableCaption", "Table Caption", 240, 120, SINGLE, props="<w:keepNext/>{spacing}" + CENTER, rpr=run(10.5)),
    "CaptionedFigure": paragraph("CaptionedFigure", "Captioned Figure", 120, 0, SINGLE, props="<w:keepNext/>{spacing}" + CENTER),
    "Figure": paragraph("Figure", "Figure", 120, 120, SINGLE, props="{spacing}" + CENTER),
    # 单独成行的公式：不缩进（会偏离正中），行高跟着公式走。
    "Equation": paragraph("Equation", "Equation", 120, 120, SINGLE, props="{spacing}" + CENTER, following="BodyText"),
    "DefinitionTerm": paragraph("DefinitionTerm", "Definition Term", 80, 0, props="<w:keepNext/>{spacing}", rpr=run(bold=True)),
    "Definition": paragraph("Definition", "Definition", 0, 80, props='{spacing}<w:ind w:left="480"/>'),
    "Footer": paragraph("Footer", "footer", 0, 0, SINGLE, props="{spacing}" + CENTER, rpr=run(10.5)),
    "VerbatimChar": f'<w:style w:type="character" w:styleId="VerbatimChar"><w:name w:val="Verbatim Char"/>'
                    f'{run(10, fonts=MONO)[:-8]}<w:shd w:val="clear" w:color="auto" w:fill="{CODE}"/></w:rPr></w:style>',
    "Hyperlink": '<w:style w:type="character" w:styleId="Hyperlink"><w:name w:val="Hyperlink"/><w:rPr><w:color w:val="0563C1"/></w:rPr></w:style>',
    # 三线表：上下线 1.5 磅，表头下面 1 磅，没有竖线和底色。表头有好几行时由 WordTouchUp.swift 把线移到最后一行下面。
    "Table": '<w:style w:type="table" w:styleId="Table"><w:name w:val="Table"/><w:qFormat/>'
             f'<w:pPr><w:spacing w:before="0" w:after="0" w:line="{SINGLE}" w:lineRule="auto"/></w:pPr>{run(10.5)}'
             f'<w:tblPr><w:jc w:val="center"/><w:tblBorders>{border("top", 12, "auto")}{border("bottom", 12, "auto")}</w:tblBorders>'
             '<w:tblCellMar><w:top w:w="60" w:type="dxa"/><w:left w:w="140" w:type="dxa"/><w:bottom w:w="60" w:type="dxa"/><w:right w:w="140" w:type="dxa"/></w:tblCellMar></w:tblPr>'
             f'<w:tcPr><w:vAlign w:val="center"/></w:tcPr>'
             f'<w:tblStylePr w:type="firstRow"><w:rPr><w:b/><w:bCs/></w:rPr><w:tcPr><w:tcBorders>{border("bottom", 8, "auto")}</w:tcBorders></w:tcPr></w:tblStylePr></w:style>',
}

NAMESPACE = 'xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"'
RELATIONSHIPS = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
# 页脚居中的页码。
FOOTER = (f'<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n<w:ftr {NAMESPACE}><w:p><w:pPr><w:pStyle w:val="Footer"/></w:pPr>'
          '<w:r><w:fldChar w:fldCharType="begin"/></w:r><w:r><w:instrText xml:space="preserve"> PAGE </w:instrText></w:r>'
          '<w:r><w:fldChar w:fldCharType="separate"/></w:r><w:r><w:t>1</w:t></w:r><w:r><w:fldChar w:fldCharType="end"/></w:r></w:p></w:ftr>')

with tempfile.TemporaryDirectory() as folder:
    base = pathlib.Path(folder) / "base.docx"
    subprocess.run([weavon, "--no-config", "--offline", "--data-dir", "/var/empty", "-f", "markdown", "-t", "docx", "-o", base],
                   input="正文\n".encode(), check=True)
    source = zipfile.ZipFile(base)
    xml = source.read("word/styles.xml").decode()
    for style, text in styles.items():
        pattern = re.compile(r'<w:style [^>]*w:styleId="%s".*?</w:style>' % style, re.S)
        xml = pattern.sub(lambda _: text, xml, count=1) if pattern.search(xml) else xml.replace("</w:styles>", text + "</w:styles>")
    # 其余样式（代码着色等）里的默认字体、颜色也换掉。
    xml = re.sub(r'<w:docDefaults>.*?</w:docDefaults>',
                 f'<w:docDefaults><w:rPrDefault><w:rPr>{FONTS}<w:sz w:val="24"/><w:szCs w:val="24"/><w:lang w:val="en-US" w:eastAsia="zh-CN" w:bidi="ar-SA"/></w:rPr></w:rPrDefault>'
                 f'<w:pPrDefault><w:pPr><w:spacing w:before="0" w:after="0" {BODY_LINE}/></w:pPr></w:pPrDefault></w:docDefaults>',
                 xml, flags=re.S)
    document = source.read("word/document.xml").decode()
    # A4，四边 2.5 厘米，页码离下边 1.5 厘米。
    page = '<w:pgSz w:w="11906" w:h="16838"/><w:pgMar w:top="1417" w:right="1417" w:bottom="1417" w:left="1417" w:header="850" w:footer="850" w:gutter="0"/>'
    section = f'<w:sectPr xmlns:r="{RELATIONSHIPS}"><w:footerReference w:type="default" r:id="rId900"/>{page}</w:sectPr>'
    document = re.sub(r'<w:sectPr[^>]*/>|(<w:sectPr[^>]*>).*?</w:sectPr>', section, document, flags=re.S)
    assert page in document
    types = source.read("[Content_Types].xml").decode().replace(
        "</Types>", '<Override PartName="/word/footer1.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.footer+xml"/></Types>')
    links = source.read("word/_rels/document.xml.rels").decode().replace(
        "</Relationships>", f'<Relationship Id="rId900" Type="{RELATIONSHIPS}/footer" Target="footer1.xml"/></Relationships>')
    changed = {"[Content_Types].xml": types, "word/_rels/document.xml.rels": links, "word/styles.xml": xml, "word/document.xml": document, "word/footer1.xml": FOOTER}
    output.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(output, "w", zipfile.ZIP_DEFLATED) as target:
        for name in sorted({*source.namelist(), *changed}, key=lambda n: (n != "[Content_Types].xml", n)):
            data = changed.get(name)
            info = zipfile.ZipInfo(name, (2026, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            target.writestr(info, data.encode() if data else source.read(name))
print(output.relative_to(root), output.stat().st_size, "字节")
