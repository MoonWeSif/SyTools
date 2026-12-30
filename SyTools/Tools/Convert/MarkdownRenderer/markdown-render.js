/*
 * SyTools：Markdown → 排好版的网页（docs/converter-design.md 11）。
 * 转 PDF（mode = print）、转网页（html）、给系统富文本读（richtext，转 RTF）、给 Weavon 读（exchange，转 Word、ODT、EPUB）、预览共用。
 * 输入放在页面里的两个 JSON 块：sy-source（Markdown 原文）、sy-options（选项）。
 * 渲染结果放进 <main class="doc">，给 App 读的信息放在 window.__syMeta。
 */
(function () {
  'use strict';

  var read = function (id) { return JSON.parse(document.getElementById(id).textContent); };
  var options = read('sy-options');
  var mode = options.mode || 'print';
  var meta = { title: '', author: '', headings: [], error: '' };
  window.__syMeta = meta;

  function escapeHTML(text) {
    return String(text).replace(/[&<>"]/g, function (c) {
      return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[c];
    });
  }

  // ---------- 文件开头的 YAML（--- 之间） ----------

  function splitFrontMatter(text) {
    var info = {};
    var match = /^---[ \t]*\r?\n([\s\S]*?)\r?\n(?:---|\.\.\.)[ \t]*(?:\r?\n|$)/.exec(text);
    if (!match) return { body: text, info: info, lines: 0 };
    match[1].split(/\r?\n/).forEach(function (line) {
      var pair = /^([A-Za-z_][\w-]*)\s*:\s*(.*)$/.exec(line);
      if (!pair) return;
      var value = pair[2].trim().replace(/^(['"])(.*)\1$/, '$2');
      if (value) info[pair[1].toLowerCase()] = value;
    });
    return { body: text.slice(match[0].length), info: info, lines: match[0].split('\n').length - 1 };
  }

  // ---------- 公式：$…$、$$…$$、\(…\)、\[…\]、```math ----------

  // \( 和 \[ 本来是 Markdown 里「写一个普通括号」的转义，AI 工具又常用它们包公式：内容像公式才当公式。
  function looksLikeMath(tex, display) {
    var text = tex.trim();
    if (!text) return false;
    if (/\\[A-Za-z]/.test(text)) return true;
    if (/[\u3040-\u30ff\u3400-\u9fff]/.test(text)) return false;
    if (display) return /[\^_=]/.test(text);
    return /[\^_=+\-*\/<>|]/.test(text) || (/^[A-Za-z0-9.,'()\s]{1,12}$/.test(text) && !/[A-Za-z]{3,}/.test(text));
  }

  function renderMath(tex, display) {
    if (mode === 'richtext') {
      return display ? '<p><code>' + escapeHTML(tex.trim()) + '</code></p>' : '<code>' + escapeHTML(tex) + '</code>';
    }
    try {
      return window.temml.renderToString(tex, { displayMode: display, throwOnError: true, annotate: true });
    } catch (error) {
      return '<span class="math-error" title="' + escapeHTML(error.message || '') + '">' + escapeHTML(display ? '$$' + tex + '$$' : '$' + tex + '$') + '</span>';
    }
  }

  // ---------- 公式编号：\tag{1}、equation / align 环境、\label 和 \eqref ----------

  // temml 给带编号的公式套一张宽 100% 的表格，系统的网页引擎排不出来（整个公式消失，2026-12-30 实测），
  // Weavon 又不认 \tag。所以编号从公式里拿出来自己排：公式居中，编号靠右。
  var equationNumbers = {};
  var lastAutoNumber = 0;
  var tagPattern = /\\tag(\*?)\s*\{((?:[^{}]|\{[^{}]*\})*)\}/g;

  // 返回 { tex: 不带编号的公式, number: 整个公式的编号（没有为空） }。
  function splitEquation(source) {
    var tex = source.trim();
    // 会自动编号的环境换成不编号的；没写 \tag、\label 的公式不加编号（和多数 Markdown 编辑器一样）。
    var environment = /^\\begin\{(equation|align|alignat|flalign|gather|multline)(\*?)\}([\s\S]*)\\end\{\1\2\}$/.exec(tex);
    var aligned = false;
    if (environment && environment[3].indexOf('\\end{' + environment[1] + environment[2] + '}') === -1) {
      var inner = { equation: '', align: 'aligned', flalign: 'aligned', alignat: 'alignedat', gather: 'gathered', multline: 'gathered' }[environment[1]];
      aligned = inner === 'aligned';
      tex = inner ? '\\begin{' + inner + '}' + environment[3] + '\\end{' + inner + '}' : environment[3].trim();
    }
    var labels = [];
    tex = tex.replace(/\\label\s*\{([^{}]*)\}/g, function (all, name) { labels.push(name.trim()); return ''; })
      .replace(/\\(?:nonumber|notag)(?![A-Za-z])/g, '');
    var tags = [];
    var plain = function (star, text) {
      var number = text.replace(/\$/g, '').trim();
      return star ? number : '(' + number + ')';
    };
    tex.replace(tagPattern, function (all, star, text) { tags.push(plain(star, text)); return all; });
    if (tags.length > 1) {
      // 每行一个编号：跟在各行后面。
      tex = tex.replace(tagPattern, function (all, star, text) { return (aligned ? '&&' : '') + '\\qquad\\text{' + plain(star, text) + '}'; });
      labels.forEach(function (name, index) { equationNumbers[name] = tags[index] || tags[0]; });
      return { tex: tex, number: '' };
    }
    tex = tex.replace(tagPattern, '').trim();
    var number = tags[0] || '';
    if (!number && labels.length) {
      lastAutoNumber += 1;
      number = '(' + lastAutoNumber + ')';
    }
    labels.forEach(function (name) { equationNumbers[name] = number; });
    return { tex: tex, number: number };
  }

  // 单独成行的公式。
  function renderEquation(source) {
    if (mode === 'richtext') return '<div class="math-block">' + renderMath(source, true) + '</div>\n';
    var equation = splitEquation(source);
    if (!equation.number) return '<div class="math-block">' + renderMath(equation.tex, true) + '</div>\n';
    // 给 Weavon 的：编号跟在公式后面，前面的隐形字符 U+2063 是记号，转 Word 时据此改成靠右（WordEquationNumbers.swift）。
    if (mode === 'exchange') return '<div class="math-block">' + renderMath(equation.tex + ' \\quad\\text{\u2063' + equation.number + '}', true) + '</div>\n';
    return '<div class="math-block numbered"><div class="math-body">' + renderMath(equation.tex, true) + '</div>' +
      '<div class="math-number">' + escapeHTML(equation.number) + '</div></div>\n';
  }

  // \eqref{名字}、\ref{名字}：先占位，等所有公式都编好号再填（引用可以写在公式前面）。
  function renderReference(kind, name) {
    return '<span class="math-ref" data-kind="' + kind + '" data-name="' + escapeHTML(name.trim()) + '"></span>';
  }

  function fillReferences(main) {
    main.querySelectorAll('.math-ref').forEach(function (span) {
      var name = span.getAttribute('data-name');
      var number = equationNumbers[name];
      var text = number ? (span.getAttribute('data-kind') === 'ref' ? number.replace(/^\((.*)\)$/, '$1') : number) : '\\' + span.getAttribute('data-kind') + '{' + name + '}';
      span.replaceWith(document.createTextNode(text));
    });
  }

  function mathPlugin(md) {
    // 行内：$ 后面不能是空格，结尾的 $ 前面不能是空格、后面不能是数字（「$5 和 $10」不算公式）。
    md.inline.ruler.after('escape', 'math_inline', function (state, silent) {
      var src = state.src;
      var start = state.pos;
      if (src.charCodeAt(start) !== 0x24 /* $ */) return false;
      if (src.charCodeAt(start + 1) === 0x24) {
        // 写在一行文字里的 $$…$$。
        var close = src.indexOf('$$', start + 2);
        if (close === -1 || close + 2 > state.posMax || !src.slice(start + 2, close).trim()) return false;
        if (!silent) state.push('math_inline_display', 'math', 0).content = src.slice(start + 2, close).trim();
        state.pos = close + 2;
        return true;
      }
      var next = src.charAt(start + 1);
      if (!next || /\s/.test(next)) return false;
      var end = start + 1;
      for (;;) {
        end = src.indexOf('$', end);
        if (end === -1) return false;
        if (src.charAt(end - 1) === '\\') { end += 1; continue; }
        break;
      }
      if (/\s/.test(src.charAt(end - 1))) return false;
      if (/\d/.test(src.charAt(end + 1))) return false;
      if (!silent) {
        var token = state.push('math_inline', 'math', 0);
        token.content = src.slice(start + 1, end);
      }
      state.pos = end + 1;
      return true;
    });

    // 写在正文里的 \eqref{…}、\ref{…}：名字在某个公式的 \label 里才算。
    md.inline.ruler.before('escape', 'math_reference', function (state, silent) {
      if (state.src.charCodeAt(state.pos) !== 0x5c /* \ */) return false;
      var match = /^\\(eqref|ref)\{([^{}\n]+)\}/.exec(state.src.slice(state.pos, state.pos + 200));
      if (!match || (state.env.equationLabels || []).indexOf(match[2].trim()) === -1) return false;
      if (!silent) {
        var token = state.push('math_reference', '', 0);
        token.meta = { kind: match[1], name: match[2] };
      }
      state.pos += match[0].length;
      return true;
    });

    // 行内的 \(…\)，和写在一段文字里的 \[…\]。
    md.inline.ruler.before('escape', 'math_bracket', function (state, silent) {
      var src = state.src;
      var start = state.pos;
      if (src.charCodeAt(start) !== 0x5c /* \ */) return false;
      var open = src.charAt(start + 1);
      if (open !== '(' && open !== '[') return false;
      if (src.charAt(start - 1) === '\\') return false;
      var end = src.indexOf(open === '(' ? '\\)' : '\\]', start + 2);
      if (end === -1 || end >= state.posMax) return false;
      var content = src.slice(start + 2, end);
      if (!looksLikeMath(content, open === '[')) return false;
      if (!silent) {
        var token = state.push(open === '(' ? 'math_inline' : 'math_inline_display', 'math', 0);
        token.content = content.trim();
      }
      state.pos = end + 2;
      return true;
    });

    // 单独成段的 \[ … \]：可以跨行。
    md.block.ruler.after('blockquote', 'math_bracket_block', function (state, startLine, endLine, silent) {
      var pos = state.bMarks[startLine] + state.tShift[startLine];
      if (state.src.slice(pos, pos + 2) !== '\\[') return false;
      var lines = [];
      for (var line = startLine; line < endLine; line++) {
        var from = state.bMarks[line] + state.tShift[line];
        var text = state.src.slice(from, state.eMarks[line]);
        if (line > startLine && (state.isEmpty(line) || state.tShift[line] + state.blkIndent < 0)) return false;
        if (line === startLine) text = text.slice(2);
        var close = text.indexOf('\\]');
        if (close !== -1) {
          if (text.slice(close + 2).trim()) return false;
          lines.push(text.slice(0, close));
          var content = lines.join('\n').trim();
          if (!looksLikeMath(content, true)) return false;
          if (silent) return true;
          state.line = line + 1;
          var token = state.push('math_block', 'math', 0);
          token.block = true;
          token.map = [startLine, state.line];
          token.content = content;
          return true;
        }
        lines.push(text);
      }
      return false;
    }, { alt: ['paragraph', 'reference', 'blockquote', 'list'] });

    // 独立一行：$$ 开头，到某行以 $$ 结尾。
    md.block.ruler.after('blockquote', 'math_block', function (state, startLine, endLine, silent) {
      var pos = state.bMarks[startLine] + state.tShift[startLine];
      var max = state.eMarks[startLine];
      if (state.src.slice(pos, pos + 2) !== '$$') return false;
      var first = state.src.slice(pos + 2, max);
      var last = '';
      var line = startLine;
      var found = false;
      if (first.trim().length > 1 && first.trim().slice(-2) === '$$') {
        first = first.trim().slice(0, -2);
        found = true;
      }
      if (silent) return true;
      while (!found) {
        line += 1;
        if (line >= endLine) break;
        pos = state.bMarks[line] + state.tShift[line];
        max = state.eMarks[line];
        if (pos < max && state.tShift[line] < state.blkIndent) break;
        var content = state.src.slice(pos, max).trim();
        if (content.slice(-2) === '$$') {
          last = content.slice(0, -2);
          found = true;
        }
      }
      if (!found) return false;
      state.line = line + 1;
      var token = state.push('math_block', 'math', 0);
      token.block = true;
      token.map = [startLine, state.line];
      var inner = line > startLine ? state.getLines(startLine + 1, line, state.tShift[startLine], true) : '';
      token.content = [first, inner, last].join('\n').trim();
      return true;
    }, { alt: ['paragraph', 'reference', 'blockquote', 'list'] });

    md.renderer.rules.math_inline = function (tokens, index) {
      var reference = /^\s*\\(eqref|ref)\{([^{}]+)\}\s*$/.exec(tokens[index].content);
      return reference ? renderReference(reference[1], reference[2]) : renderMath(tokens[index].content, false);
    };
    md.renderer.rules.math_reference = function (tokens, index) { return renderReference(tokens[index].meta.kind, tokens[index].meta.name); };
    // 夹在文字里的：编号跟在公式后面。
    md.renderer.rules.math_inline_display = function (tokens, index) {
      if (mode === 'richtext') return renderMath(tokens[index].content, true);
      var equation = splitEquation(tokens[index].content);
      return renderMath(equation.tex + (equation.number ? ' \\quad\\text{' + equation.number + '}' : ''), true);
    };
    md.renderer.rules.math_block = function (tokens, index) { return renderEquation(tokens[index].content); };
  }

  // ---------- 加粗、斜体、删除线挨着中文标点 ----------

  // 标准规则按空格分词：「这是**“重点”**内容」里的 ** 前后不是空格又挨着标点，不算加粗，还会和后面的 ** 错配。
  // 中文不用空格分词，标点另一边是中文时也算有效的开头、结尾。
  function cjkEmphasisPlugin(md) {
    var prototype = md.inline.State.prototype;
    var original = prototype.scanDelims;
    var cjk = /[\u2e80-\u312f\u3190-\u4dbf\u4e00-\u9fff\uac00-\ud7af\uf900-\ufaff\ufe30-\ufe4f\uff00-\uffef]/;
    var isPunctuation = function (c) { return md.utils.isMdAsciiPunct(c.charCodeAt(0)) || md.utils.isPunctChar(c); };
    prototype.scanDelims = function (start, canSplitWord) {
      var result = original.call(this, start, canSplitWord);
      var marker = this.src.charAt(start);
      if (marker !== '*' && marker !== '~') return result;
      var before = start > 0 ? this.src.charAt(start - 1) : ' ';
      var after = start + result.length < this.posMax ? this.src.charAt(start + result.length) : ' ';
      if (!cjk.test(before) && !cjk.test(after)) return result;
      if (!/\s/.test(after) && isPunctuation(after)) result.can_open = true;
      if (!/\s/.test(before) && isPunctuation(before)) result.can_close = true;
      return result;
    };
  }

  // ---------- 任务列表：- [ ] / - [x] ----------

  function taskListPlugin(md) {
    md.core.ruler.after('inline', 'task_lists', function (state) {
      var tokens = state.tokens;
      for (var i = 2; i < tokens.length; i++) {
        var inline = tokens[i];
        if (inline.type !== 'inline' || tokens[i - 1].type !== 'paragraph_open' || tokens[i - 2].type !== 'list_item_open') continue;
        var match = /^\[([ xX])\][ \t]/.exec(inline.content);
        if (!match || !inline.children.length || inline.children[0].type !== 'text') continue;
        var checked = match[1] !== ' ';
        var first = inline.children[0];
        first.content = first.content.replace(/^\[[ xX]\][ \t]/, '');
        var box = new state.Token('html_inline', '', 0);
        box.content = mode === 'richtext' || mode === 'exchange'
          ? (checked ? '☑ ' : '☐ ')
          : '<span class="task-box' + (checked ? ' checked' : '') + '"></span>';
        inline.children.unshift(box);
        tokens[i - 2].attrJoin('class', 'task-item');
        for (var j = i - 3; j >= 0; j--) {
          if (tokens[j].type === 'bullet_list_open' || tokens[j].type === 'ordered_list_open') {
            if (tokens[j].level === tokens[i - 2].level - 1) { tokens[j].attrJoin('class', 'task-list'); break; }
          }
        }
      }
    });
  }

  // ---------- 代码块 ----------

  function languageName(language) {
    var definition = window.hljs && window.hljs.getLanguage(language);
    return definition && definition.name ? definition.name : language;
  }

  function highlight(code, language) {
    if (mode !== 'richtext' && mode !== 'exchange' && language && window.hljs && window.hljs.getLanguage(language)) {
      try { return window.hljs.highlight(code, { language: language, ignoreIllegals: true }).value; } catch (error) { /* 用原文 */ }
    }
    return escapeHTML(code);
  }

  // ---------- 安全：原文里的 HTML 只留排版，不留脚本 ----------

  // 先在一份不会运行的文档里解析，去掉脚本再放进页面。页面本身也有内容安全策略挡着（MarkdownRenderer.pageHTML）。
  function parseSafely(html) {
    var parsed = new DOMParser().parseFromString('<!DOCTYPE html><body>' + html, 'text/html');
    parsed.querySelectorAll('script, object, embed, base, meta').forEach(function (element) { element.remove(); });
    parsed.querySelectorAll('*').forEach(function (element) {
      Array.prototype.slice.call(element.attributes).forEach(function (attribute) {
        var name = attribute.name.toLowerCase();
        var value = attribute.value.replace(/[\u0000-\u0020]/g, '').toLowerCase();
        if (/^on/.test(name) || name === 'srcdoc' || (/^(href|src|action|formaction|xlink:href)$/.test(name) && /^(javascript|vbscript):/.test(value))) {
          element.removeAttribute(attribute.name);
        }
      });
    });
    return parsed.body;
  }

  // 图片：粘贴进草稿的图片（options.assets）指到草稿的图片文件夹；记下原文里写的地址，找不到时好提示。
  function resolveImages(body) {
    var assets = options.assets || [];
    body.querySelectorAll('img').forEach(function (image) {
      var source = image.getAttribute('src') || '';
      var name = source;
      try { name = decodeURIComponent(source); } catch (error) { /* 用原文 */ }
      image.setAttribute('data-sy-src', name);
      // 转 Word 等不联网：网上的图片换成链接。
      if (mode === 'exchange' && /^(https?:)?\/\//i.test(source)) { replaceImage(image, source); return; }
      if (assets.indexOf(name) !== -1) image.setAttribute('src', options.assetBase + encodeURIComponent(name));
      else if (options.absoluteImages && source && !/^[a-z][a-z0-9+.-]*:/i.test(source)) image.setAttribute('src', new URL(source, document.baseURI).href);
    });
  }

  // 带不上的图片换成文字「［图片：说明］」，网上的可以点开。
  var droppedImages = 0;
  function replaceImage(image, address) {
    droppedImages += 1;
    var description = (image.getAttribute('alt') || image.getAttribute('title') || image.getAttribute('data-sy-src') || '').trim();
    var text = image.ownerDocument.createElement(address && !image.closest('a') ? 'a' : 'span');
    if (address && text.tagName === 'A') text.href = address;
    text.textContent = '［图片' + (description ? '：' + description : '') + '］';
    var figure = image.closest('figure');
    if (!figure) { image.replaceWith(text); return; }
    var paragraph = image.ownerDocument.createElement('p');
    paragraph.appendChild(text);
    figure.replaceWith(paragraph);
  }

  // 图片都加载完以后：把打不开的换成文字，返回一共换了几张。
  window.__syDropMissingImages = function () {
    document.querySelectorAll('main img').forEach(function (image) {
      if (image.complete && image.naturalWidth === 0) replaceImage(image, '');
    });
    document.querySelectorAll('main [data-sy-src]').forEach(function (image) { image.removeAttribute('data-sy-src'); });
    return droppedImages;
  };

  window.__syMissingImages = function () {
    return Array.prototype.filter.call(document.querySelectorAll('main img'), function (image) { return image.complete && image.naturalWidth === 0; })
      .map(function (image) { return image.getAttribute('data-sy-src') || ''; });
  };

  // ---------- 渲染 ----------

  function render() {
    var source = read('sy-source').replace(/^﻿/, '');
    var split = splitFrontMatter(source);
    var info = split.info;

    var md = window.markdownit({ html: true, linkify: true, typographer: false, breaks: false });
    md.use(window.markdownitFootnote).use(window.markdownitDeflist).use(mathPlugin).use(taskListPlugin).use(cjkEmphasisPlugin);
    // 标题在原文第几行（编辑窗口的预览跟着光标滚动用）。
    md.core.ruler.push('heading_lines', function (state) {
      state.tokens.forEach(function (token) {
        if (token.type === 'heading_open' && token.map) token.attrSet('data-line', String(token.map[0] + split.lines));
      });
    });

    md.renderer.rules.fence = function (tokens, index) {
      var token = tokens[index];
      var language = (token.info || '').trim().split(/\s+/)[0].toLowerCase();
      var code = token.content.replace(/\n$/, '');
      if (language === 'math' || language === 'latex' || language === 'tex') {
        return renderEquation(code);
      }
      if (mode === 'exchange') return '<pre><code' + (language ? ' class="language-' + escapeHTML(language) + '"' : '') + '>' + escapeHTML(code) + '</code></pre>\n';
      var label = language ? ' data-lang="' + escapeHTML(languageName(language)) + '"' : '';
      var cls = language ? ' class="hljs language-' + escapeHTML(language) + '"' : ' class="hljs"';
      return '<pre' + label + '><code' + cls + '>' + highlight(code, language) + '</code></pre>\n';
    };
    md.renderer.rules.code_block = function (tokens, index) {
      return '<pre><code class="hljs">' + escapeHTML(tokens[index].content.replace(/\n$/, '')) + '</code></pre>\n';
    };
    // 脚注编号不带方括号；脚注区不要那条 <hr>（样式里画上边线）。
    md.renderer.rules.footnote_caption = function (tokens, index) {
      var number = String(Number(tokens[index].meta.id) + 1);
      return tokens[index].meta.subId > 0 ? number + ':' + tokens[index].meta.subId : number;
    };
    // 脚注编号前加一个「不折行」的隐形字符（U+2060），编号不会被折到下一行行首。
    var footnoteRef = md.renderer.rules.footnote_ref;
    md.renderer.rules.footnote_ref = function (tokens, index, opts, env, self) {
      return (mode === 'exchange' ? '' : '\u2060') + footnoteRef(tokens, index, opts, env, self);
    };
    md.renderer.rules.footnote_block_open = function () {
      return '<section class="footnotes">\n<ol class="footnotes-list">\n';
    };

    var main = document.createElement('main');
    main.className = 'doc' + (options.indent ? ' indent' : '');
    var labels = (split.body.match(/\\label\s*\{[^{}]*\}/g) || []).map(function (label) { return label.replace(/^[^{]*\{|\}$/g, '').trim(); });
    var body = parseSafely(md.render(split.body, { equationLabels: labels }));
    fillReferences(body);
    resolveImages(body);
    while (body.firstChild) main.appendChild(document.adoptNode(body.firstChild));
    document.body.appendChild(main);

    // 折叠块（<details>）：PDF 和富文本里没法点开，全部展开。
    if (mode !== 'html') main.querySelectorAll('details').forEach(function (details) { details.open = true; });
    groupMathCells(main);
    if (mode !== 'exchange') keepTableTitles(main);
    convertAlerts(main);
    convertFigures(main);
    var titleHeading = addTitleBlock(main, info);
    collectHeadings(main, titleHeading);
    if (options.toc && mode === 'print') addTableOfContents(main, titleHeading);
    main.querySelectorAll('[data-line]').forEach(function (heading) { heading.removeAttribute('data-line'); });
    if (mode === 'exchange') prepareExchange(main, info);

    meta.title = info.title || (titleHeading ? titleHeading.textContent.trim() : '') || firstHeadingText(main) || options.fallbackTitle || '';
    meta.author = info.author || '';
    document.title = meta.title;
  }

  // 给 Weavon 读的网页：脚注标上它认得的 role，提示框、折叠块的标题加粗，去掉只有我们自己用的属性。
  function prepareExchange(main, info) {
    main.querySelectorAll('sup.footnote-ref').forEach(function (sup) {
      var link = sup.querySelector('a');
      if (!link) return;
      link.setAttribute('role', 'doc-noteref');
      sup.replaceWith(link);
    });
    main.querySelectorAll('section.footnotes').forEach(function (section) { section.setAttribute('role', 'doc-endnotes'); });
    main.querySelectorAll('a.footnote-backref').forEach(function (link) { link.remove(); });
    main.querySelectorAll('.alert-title, summary').forEach(function (title) { title.innerHTML = '<strong>' + title.innerHTML + '</strong>'; });
    main.querySelectorAll('summary').forEach(function (summary) {
      var paragraph = document.createElement('p');
      while (summary.firstChild) paragraph.appendChild(summary.firstChild);
      summary.replaceWith(paragraph);
    });
    main.querySelectorAll('[id^="sy-h-"]').forEach(function (heading) { heading.removeAttribute('id'); });
    var h1s = main.querySelectorAll('h1');
    // 正文开头已经有唯一的一级标题：它就是标题，不再另排一个。
    var ownTitle = h1s.length === 1 && main.firstElementChild === h1s[0];
    var head = !ownTitle && info.title ? '<title>' + escapeHTML(info.title) + '</title>' : '';
    ['subtitle', 'author', 'date'].forEach(function (key) {
      if (!ownTitle && info[key]) head += '<meta name="' + key + '" content="' + escapeHTML(info[key]) + '">';
    });
    window.__syHead = head;
  }

  // 多行公式的一格里有好几个符号时，包成一组：不包的话，系统的网页引擎靠右对齐时会把每个符号各自推到右边，叠在一起。
  function groupMathCells(main) {
    main.querySelectorAll('mtd.tml-right, mtd.tml-left').forEach(function (cell) {
      if (cell.childNodes.length < 2) return;
      var row = document.createElementNS('http://www.w3.org/1998/Math/MathML', 'mrow');
      while (cell.firstChild) row.appendChild(cell.firstChild);
      cell.appendChild(row);
    });
  }

  // 「表 1　……」单独一段、后面紧跟表格：和表格排在同一页。
  function keepTableTitles(main) {
    main.querySelectorAll('p + table').forEach(function (table) {
      var title = table.previousElementSibling;
      if (!/^\s*(表|table)\s*[0-9一二三四五六七八九十A-Z]/i.test(title.textContent) || title.textContent.length >= 80) return;
      // 很长的表格本来就要跨页，不包。
      if (table.rows.length > 25) return;
      var group = document.createElement('div');
      group.className = 'titled-table';
      title.parentNode.insertBefore(group, title);
      group.appendChild(title);
      group.appendChild(table);
    });
  }

  // > [!NOTE] 这类提示框。
  function convertAlerts(main) {
    var titles = { note: '注意', tip: '提示', important: '重要', warning: '警告', caution: '小心' };
    main.querySelectorAll('blockquote').forEach(function (quote) {
      var first = quote.firstElementChild;
      if (!first || first.tagName !== 'P') return;
      var match = /^\s*\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\]\s*/i.exec(first.innerHTML);
      if (!match) return;
      var kind = match[1].toLowerCase();
      quote.classList.add('alert', 'alert-' + kind);
      first.innerHTML = first.innerHTML.slice(match[0].length).replace(/^<br>\s*/, '');
      if (!first.textContent.trim() && !first.querySelector('img')) first.remove();
      var title = document.createElement('p');
      title.className = 'alert-title';
      title.textContent = titles[kind];
      quote.insertBefore(title, quote.firstChild);
    });
  }

  // 单独成段的图片：居中，下面写图注「图 1　说明」。
  function convertFigures(main) {
    var number = 0;
    main.querySelectorAll('p').forEach(function (paragraph) {
      var images = paragraph.querySelectorAll('img');
      if (images.length !== 1) return;
      var image = images[0];
      var wrapper = image.parentElement.tagName === 'A' && image.parentElement.parentElement === paragraph ? image.parentElement : image;
      if (wrapper.parentElement !== paragraph || paragraph.textContent.trim() !== '') return;
      var figure = document.createElement('figure');
      figure.appendChild(wrapper);
      var caption = (image.getAttribute('title') || image.getAttribute('alt') || '').trim();
      if (caption) {
        number += 1;
        var figcaption = document.createElement('figcaption');
        if (!/^(图|figure|fig\.?)\s*[0-9一二三四五六七八九十]/i.test(caption)) {
          var label = document.createElement('span');
          label.className = 'figure-number';
          label.textContent = '图 ' + number + (mode === 'exchange' ? '　' : '');
          figcaption.appendChild(label);
        }
        figcaption.appendChild(document.createTextNode(caption));
        figure.appendChild(figcaption);
      }
      paragraph.replaceWith(figure);
    });
  }

  // YAML 里有标题：正文开头不是一级标题时，排一个标题块（标题、副标题、作者、日期）。
  // 返回当作文档标题的那个一级标题（全文只有开头一个一级标题时），目录不列它。
  function addTitleBlock(main, info) {
    var first = main.firstElementChild;
    var h1s = main.querySelectorAll('h1');
    if (first && first.tagName === 'H1' && h1s.length === 1) return first;
    // 给 Weavon 的：标题放在网页属性里，它会排成 Word 的「标题」样式。
    if (!info.title || mode === 'exchange') return null;
    var header = document.createElement('header');
    header.className = 'doc-title';
    var html = '<div class="title">' + escapeHTML(info.title) + '</div>';
    if (info.subtitle) html += '<div class="subtitle">' + escapeHTML(info.subtitle) + '</div>';
    var parts = [info.author, info.date].filter(Boolean);
    if (parts.length) html += '<div class="meta">' + parts.map(function (part) { return '<span>' + escapeHTML(part) + '</span>'; }).join('') + '</div>';
    header.innerHTML = html;
    main.insertBefore(header, main.firstChild);
    return null;
  }

  function firstHeadingText(main) {
    var heading = main.querySelector('h1, h2');
    return heading ? heading.textContent.trim() : '';
  }

  // 给每个标题编号；打印时让标题文字链接到自己，App 从 PDF 里的链接位置知道每个标题在第几页。
  function collectHeadings(main, titleHeading) {
    main.querySelectorAll('h1, h2, h3, h4, h5, h6').forEach(function (heading, index) {
      if (heading.closest('blockquote, li, table, nav')) return;
      var id = 'sy-h-' + index;
      heading.id = id;
      meta.headings.push({ level: Number(heading.tagName.charAt(1)), text: heading.textContent.trim(), id: id, isTitle: heading === titleHeading,
        line: heading.hasAttribute('data-line') ? Number(heading.getAttribute('data-line')) : -1 });
      if (mode !== 'print') return;
      var anchor = document.createElement('a');
      anchor.className = 'sy-self';
      anchor.href = '#' + id;
      if (heading.querySelector('a')) {
        // 标题里本来就有链接：不能嵌套，只在开头放一个看不见的小链接。
        anchor.textContent = '​';
        heading.insertBefore(anchor, heading.firstChild);
      } else {
        while (heading.firstChild) anchor.appendChild(heading.firstChild);
        heading.appendChild(anchor);
      }
    });
  }

  // 目录页：一到三级标题，页码由 App 排完版后填（window.__sySetPages）。
  function addTableOfContents(main, titleHeading) {
    var entries = meta.headings.filter(function (heading) { return !heading.isTitle && heading.level <= 3; });
    if (!entries.length) return;
    var top = Math.min.apply(null, entries.map(function (heading) { return heading.level; }));
    var nav = document.createElement('nav');
    nav.className = 'toc';
    var html = '<div class="toc-title">目录</div><ol>';
    entries.forEach(function (heading) {
      var depth = Math.min(3, heading.level - top + 1);
      html += '<li class="toc-' + depth + '"><a href="#' + heading.id + '"><span class="toc-text">' + escapeHTML(heading.text) +
        '</span><span class="toc-dots"></span><span class="toc-page" data-for="' + heading.id + '">00</span></a></li>';
    });
    nav.innerHTML = html + '</ol>';
    // 有文档标题：目录放在第一个章节标题前（标题、作者日期这些留在目录上面）；没有就放在最前面。
    if (titleHeading || main.querySelector('header.doc-title')) {
      var firstEntry = document.getElementById(entries[0].id);
      firstEntry.parentNode.insertBefore(nav, firstEntry);
    } else {
      main.insertBefore(nav, main.firstChild);
    }
  }

  window.__sySetPages = function (pages) {
    document.querySelectorAll('nav.toc .toc-page').forEach(function (span) {
      var page = pages[span.getAttribute('data-for')];
      span.textContent = page ? String(page) : '';
    });
    return true;
  };

  try {
    render();
  } catch (error) {
    meta.error = String(error && error.message || error);
    var pre = document.createElement('pre');
    pre.textContent = read('sy-source');
    document.body.appendChild(pre);
  }
})();
