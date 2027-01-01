// The vendored parsers use these; the oldest supported systems do not have them.
const define = (target, name, value) => {
  if (!target[name]) Object.defineProperty(target, name, {value, configurable: true, writable: true});
};
define(Array.prototype, 'at', function (index) { return this[index < 0 ? this.length + index : index]; });
define(Array.prototype, 'findLastIndex', function (test, self) {
  for (let index = this.length - 1; index >= 0; index--) if (test.call(self, this[index], index, this)) return index;
  return -1;
});
define(Object, 'groupBy', (items, key) => {
  const groups = Object.create(null);
  let index = 0;
  for (const item of items) (groups[key(item, index++)] ||= []).push(item);
  return groups;
});
define(Map, 'groupBy', (items, key) => {
  const groups = new Map();
  let index = 0;
  for (const item of items) {
    const group = key(item, index++);
    if (groups.has(group)) groups.get(group).push(item); else groups.set(group, [item]);
  }
  return groups;
});
