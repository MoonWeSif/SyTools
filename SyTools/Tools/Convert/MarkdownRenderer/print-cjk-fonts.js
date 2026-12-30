/*
 * 网页文件转 PDF 前运行：给页面里的中文接上冬青黑体（docs/converter-design.md 11）。
 * 苹方、黑体写进 PDF 后，「一、文、行」这类字复制出来会变成部首字符；冬青黑体没有这个问题。
 * 只对汉字和全角标点生效（unicode-range），英文保持页面自己的字体；宋体、楷体这类衬线中文保持原样（没有合适的替代）。
 */
(function () {
  'use strict';
  var ranges = 'U+2E80-2FDF, U+3000-303F, U+3400-4DBF, U+4E00-9FFF, U+F900-FAFF, U+FE30-FE4F, U+FF00-FFEF';
  var style = document.createElement('style');
  style.textContent =
    '@font-face { font-family: "SyTools CJK"; src: local("HiraginoSansGB-W3"); font-weight: 100 500; unicode-range: ' + ranges + '; }\n' +
    '@font-face { font-family: "SyTools CJK"; src: local("HiraginoSansGB-W6"); font-weight: 600 900; unicode-range: ' + ranges + '; }';
  (document.head || document.documentElement).appendChild(style);
  if (!document.body) return true;

  var serif = /song|宋|ming|mincho|fangsong|仿宋|kai|楷/i;
  function isSerif(family) {
    return family.split(',').some(function (name) {
      name = name.trim().replace(/^["']|["']$/g, '');
      return name === 'serif' || serif.test(name);
    });
  }

  // 先全部读完再改（边读边改会反复重算样式）。只改自己声明了字体的元素，其余的继承过来。
  var elements = [document.body].concat(Array.prototype.slice.call(document.body.querySelectorAll('*')));
  var families = new Map();
  elements.forEach(function (element) { families.set(element, getComputedStyle(element).fontFamily); });
  elements.forEach(function (element) {
    var family = families.get(element);
    if (element !== document.body && element.parentElement && families.get(element.parentElement) === family) return;
    if (!family || family.indexOf('SyTools CJK') !== -1 || isSerif(family)) return;
    element.style.setProperty('font-family', '"SyTools CJK", ' + family, 'important');
  });
  return true;
})();
