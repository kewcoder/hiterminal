// Checks Terminal/links.js. Run by test.sh with JavaScript for Automation: osascript -l JavaScript Tests/links.js
ObjC.import('Foundation');
const source = $.NSString.stringWithContentsOfFileEncodingError('Terminal/links.js', $.NSUTF8StringEncoding, null).js;
eval(source);
const {find} = TerminalLinks;
const COLS = 60;
const row = (text, wrapped = false) => {
  const chars = [];
  for (const c of text) chars.push(c, ...(c === '界' ? [''] : []));
  while (chars.length < COLS) chars.push(' ');
  return {chars: chars.slice(0, COLS), wrapped};
};
const urls = (rows, target) => find(rows, COLS, target).map(l => l.url);
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
let checks = 0;
const check = (name, ok) => { if (!ok) throw new Error('FAIL ' + name); checks++; };

check('An address in a sentence is found without its period or closing bracket',
      same(urls([row('See https://example.com/a?b=1. (or http://x.test/p_q)')], 0),
           ['https://example.com/a?b=1', 'http://x.test/p_q']));
const placed = find([row('⏺ Open https://github.com/a/b now')], COLS, 0)[0];
check('A link covers the columns of its address', placed.start.x === 8 && placed.end.x === 29);
const wide = find([row('界 https://a.io/x')], COLS, 0)[0];
check('Wide characters before an address keep its columns', wide.start.x === 4 && wide.url === 'https://a.io/x');

const long = 'https://docs.google.com/document/d/1AbCdEfGhIjKlMnOpQrStUvWxYz/edit?usp=sharing';
const first = '  ' + long.slice(0, COLS - 2), rest = '  ' + long.slice(COLS - 2);
check('An address Claude Code breaks onto the next row is found whole, from either row',
      same(urls([row(first), row(rest)], 0), [long]) && same(urls([row(first), row(rest)], 1), [long]));
const end = find([row(first), row(rest)], COLS, 1)[0].end;
check('The broken address ends on the second row', end.row === 1 && end.x === rest.length);

check('A row xterm wrapped continues the address',
      same(urls([row(long.slice(0, COLS)), row(long.slice(COLS), true)], 1), [long]));
const edge = 'x'.repeat(COLS - 24) + ' https://example.com/';
check('A word on the next row is not glued to an address that ends at the edge',
      same(urls([row(edge), row('  and more text')], 0), ['https://example.com/']));
check('Rows with no address give none', same(urls([row('just text'), row('')], 1), []));
console.log(checks + ' terminal link checks passed');
