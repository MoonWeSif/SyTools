-- 所有转换都经过这个脚本（WeavonEngine.swift 里传给 Weavon），整理读进来的内容。

-- Word 的目录是一段段普通文字，页码也是旧的：去掉（转 PDF 时另有目录页）。
-- 其他自定义样式只留内容，不带样式名。
local function styleName(element)
  return element.attributes['custom-style']
end

function Div(element)
  local style = styleName(element)
  if not style then return nil end
  if style:lower():match('^toc%s?%d?$') or style:lower() == 'toc heading' then return {} end
  return element.content
end

function Span(element)
  if styleName(element) then return element.content end
end

function Table(element)
  element.attributes['custom-style'] = nil
  -- 嵌在格子里的表格：列宽是按整页算的，放进格子里会窄得折行，改成按内容。
  return element:walk({
    Table = function(inner)
      for index, spec in ipairs(inner.colspecs) do inner.colspecs[index] = { spec[1] } end
      return inner
    end,
  })
end

if FORMAT:match('gfm') or FORMAT:match('markdown') then
  -- 「☑」开头的列表项写成 - [x]（「☐」它自己会写成 - [ ]）。
  function BulletList(list)
    for _, item in ipairs(list.content) do
      local first = item[1]
      if first and first.content and first.content[1] and first.content[1].t == 'Str' and first.content[1].text == '☑' then
        first.content[1] = pandoc.Str('☒')
      end
    end
    return list
  end
end

if FORMAT == 'plain' then
  -- 纯文本不要 ~~删除线~~、^(上标) 这类记号。
  local function unwrap(element) return element.content end
  Strikeout, Superscript, Subscript, Emph, Strong, Underline = unwrap, unwrap, unwrap, unwrap, unwrap, unwrap
end

if FORMAT == 'docx' then
  -- 给表题、公式、图片套上模板里对应的样式（scripts/make-word-template.py），不然会按正文缩进两字。
  local function styled(name, block)
    return pandoc.Div({ block }, pandoc.Attr('', {}, { ['custom-style'] = name }))
  end

  -- 「表 1　……」「Table 1. ……」
  local function isTitle(block, chinese, english)
    if block.t ~= 'Para' and block.t ~= 'Plain' then return false end
    local text = pandoc.utils.stringify(block)
    if utf8.len(text) and utf8.len(text) >= 80 then return false end
    local rest = text:match('^%s*' .. chinese .. '%s*(.+)') or text:lower():match('^%s*' .. english .. '%s*(.+)')
    if not rest then return false end
    -- 「1」「2.3」「3-1」，附录里的「A1」「A.1」；「Table shows」不算。
    if rest:match('^%d') or rest:match('^%a[%.%-]?%d') then return true end
    for _, digit in ipairs({ '一', '二', '三', '四', '五', '六', '七', '八', '九', '十' }) do
      if rest:sub(1, #digit) == digit then return true end
    end
    return false
  end

  -- 标题里的加粗去掉：图题、表题要一样。
  local function plainTitle(block)
    return pandoc.Para(block:walk({ Strong = function(strong) return strong.content end }).content)
  end

  -- 段首自己打的「　　」去掉：样式里已经缩进两字，留着就成了四字。
  local function dropIndent(block)
    local first = block.t == 'Para' and block.content[1]
    if not first or first.t ~= 'Str' then return end
    local text = first.text
    while text:sub(1, #'　') == '　' do text = text:sub(#'　' + 1) end
    if text ~= first.text then block.content[1] = pandoc.Str(text) end
  end

  function Blocks(blocks)
    for index, block in ipairs(blocks) do
      local following = blocks[index + 1]
      dropIndent(block)
      if following and following.t == 'Table' and isTitle(block, '表', 'table') then
        blocks[index] = styled('Table Caption', plainTitle(block))
      elseif following and following.t == 'CodeBlock' and isTitle(block, '算法', 'algorithm') then
        blocks[index] = styled('Table Caption', plainTitle(block))
      elseif (block.t == 'Para' or block.t == 'Plain') and #block.content == 1 then
        local only = block.content[1]
        if only.t == 'Math' and only.mathtype == 'DisplayMath' then
          blocks[index] = styled('Equation', pandoc.Para(block.content))
        elseif only.t == 'Image' and block.t == 'Para' then
          blocks[index] = styled('Figure', block)
        end
      end
    end
    return blocks
  end
end

-- 文档自己没有标题就用文件名（sy-title）；正文有中文就标成中文，阅读器才会用对字体和断行。
function Pandoc(document)
  local meta = document.meta
  local fallback = meta['sy-title']
  meta['sy-title'] = nil
  if fallback and (not meta.title or pandoc.utils.stringify(meta.title) == '') then meta.title = fallback end
  -- Word：正文开头唯一的一级标题就是文档标题。
  if FORMAT == 'docx' and not meta.title then
    local first, count = document.blocks[1], 0
    document.blocks:walk({ Header = function(header) if header.level == 1 then count = count + 1 end end })
    if first and first.t == 'Header' and first.level == 1 and count == 1 then
      document.blocks[1] = pandoc.Div({ pandoc.Para(first.content) }, pandoc.Attr('', {}, { ['custom-style'] = 'Title' }))
    end
  end
  if FORMAT:match('epub') or FORMAT:match('html') then
    local text = pandoc.utils.stringify(document.blocks)
    local chinese, total = 0, 0
    for _, code in utf8.codes(text:sub(1, utf8.offset(text, math.min(20000, utf8.len(text) or 0) + 1) - 1)) do
      total = total + 1
      if code >= 0x4E00 and code <= 0x9FFF then chinese = chinese + 1 end
    end
    if chinese * 10 > total then meta.lang = 'zh-CN' end
  end
  return document
end
