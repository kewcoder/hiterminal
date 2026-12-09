// Finds web addresses in terminal rows so a click can open them in the browser.
//
// A row is {chars, wrapped}: chars holds one string per column ('' for the second half of a wide
// character), and wrapped says xterm continued the row above into it. Claude Code breaks a long
// address onto the next row itself, with an indent, so a row that ends in an address near the
// right edge also continues into a next row that starts with the rest of one.
(function (root) {
  const CHAR = /[A-Za-z0-9\-._~:/?#\[\]@!$&()*+,;=%]/;
  const ADDRESS = /https?:\/\/[A-Za-z0-9\-._~:/?#\[\]@!$&()*+,;=%]+/g;
  const OPEN_TAIL = /https?:\/\/[A-Za-z0-9\-._~:/?#\[\]@!$&()*+,;=%]*$/;
  const PIECE = /[\/?=&%#._\-0-9]/;
  const EDGE = 8, INDENT = 8;

  const used = row => {
    let end = row.chars.length;
    while (end > 0 && (row.chars[end - 1] === ' ' || row.chars[end - 1] === '')) end--;
    return end;
  };

  /// Drops what ends a sentence rather than an address: a final period, or a bracket it did not open.
  function trim(url) {
    const count = (c) => url.split(c).length - 1;
    for (;;) {
      const last = url[url.length - 1];
      if ('.,;:!?\''.includes(last)) { url = url.slice(0, -1); continue; }
      if (last === ')' && count('(') < count(')')) { url = url.slice(0, -1); continue; }
      if (last === ']' && count('[') < count(']')) { url = url.slice(0, -1); continue; }
      return url;
    }
  }

  /// The first run of characters on a row Claude Code continued an address onto, or null.
  function continuation(row, cols) {
    let start = 0;
    while (start < row.chars.length && row.chars[start] === ' ') start++;
    if (start === 0 || start > INDENT) return null;
    let end = start;
    while (end < row.chars.length && row.chars[end] !== ' ' && row.chars[end] !== '') end++;
    if (end === start) return null;
    const piece = row.chars.slice(start, end).join('');
    if (![...piece].every(c => CHAR.test(c))) return null;
    // A lone word such as "and" is the sentence going on, not the rest of an address.
    if (!PIECE.test(piece) && used(row) < cols - EDGE) return null;
    return start;
  }

  /// Builds the text of rows that belong together, with the column and row of each character.
  function group(rows, first, cols) {
    let text = '', where = [];
    const add = (index, from, to) => {
      for (let x = from; x < to; x++) {
        const c = rows[index].chars[x];
        // One position per UTF-16 unit, since match indexes count those.
        for (let i = 0; i < c.length; i++) { text += c[i]; where.push({x: x + 1, row: index}); }
      }
    };
    let index = first, from = 0;
    for (;;) {
      const next = rows[index + 1];
      if (next && next.wrapped) { add(index, from, rows[index].chars.length); index++; from = 0; continue; }
      add(index, from, used(rows[index]));
      if (!next || used(rows[index]) < Math.max(20, cols - EDGE) || !OPEN_TAIL.test(text)) break;
      const start = continuation(next, cols);
      if (start === null) break;
      index++; from = start;
    }
    return {text, where, last: index};
  }

  /// The addresses on row `target`, as {url, start, end} with 1-based columns and row indexes.
  function find(rows, cols, target) {
    let first = 0;
    while (first < rows.length) {
      const built = group(rows, first, cols);
      if (built.last >= target) {
        if (first > target) return [];
        const links = [];
        for (const match of built.text.matchAll(ADDRESS)) {
          const url = trim(match[0]);
          if (url.length <= 'https://'.length) continue;
          const start = built.where[match.index], end = built.where[match.index + url.length - 1];
          if (start.row <= target && end.row >= target) links.push({url, start, end});
        }
        return links;
      }
      first = built.last + 1;
    }
    return [];
  }

  root.TerminalLinks = {find, trim};
})(typeof window === 'undefined' ? this : window);
