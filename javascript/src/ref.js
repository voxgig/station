// The ref grammar is the JOINT identity model's (station-and-plugin.md
// §2, plugin design §4): a name is a package-ish specifier
// (`^[a-zA-Z@][a-zA-Z0-9.~_\-/]*$`), a tag is not (`^[a-zA-Z0-9.~_-]+$`
// or empty - it MAY start with a digit because auto-tagging assigns
// integer tags, and admits neither `@` nor `/`); both cap at 1024; the
// split is on the FIRST `$`, so `a$b$c` is a good name with a bad tag.
// Discharges the C4 divergence rows that pinned instanceRef accepting
// what plugin's grammar rejects.
const REF_NAME_RE = /^[a-zA-Z@][a-zA-Z0-9.~_\-\/]*$/
const REF_TAG_RE = /^[a-zA-Z0-9.~_-]+$/
const REF_MAX = 1024

function checkInstanceName(name) {
  if ('string' !== typeof name) { return false }
  if (0 === name.length || REF_MAX < name.length) { return false }
  return REF_NAME_RE.test(name)
}

function checkInstanceTag(tag) {
  if ('string' !== typeof tag) { return false }
  // The empty tag is an ordinary tag: the single-instance case writes
  // no tag and never learns tags exist.
  if (0 === tag.length) { return true }
  if (REF_MAX < tag.length) { return false }
  return REF_TAG_RE.test(tag)
}

const NAME_RULE =
  'a name starts with a letter or `@` and uses `[a-zA-Z0-9.~_-/]`, max 1024'

const TAG_RULE = 'a tag uses `[a-zA-Z0-9.~_-]`, max 1024'

module.exports = { NAME_RULE, TAG_RULE, checkInstanceName, checkInstanceTag }
