
// The joint ref grammar (§6.1): a name, then optionally `$` and a tag.
const REF_NAME_RE = /^[a-zA-Z@][a-zA-Z0-9.~_\-\/]*$/
const REF_TAG_RE = /^[a-zA-Z0-9.~_-]+$/
const REF_MAX = 1024

export function checkInstanceName(name: string): boolean {
  if ('string' !== typeof name) { return false }
  if (0 === name.length || REF_MAX < name.length) { return false }
  return REF_NAME_RE.test(name)
}

export function checkInstanceTag(tag: string): boolean {
  if ('string' !== typeof tag) { return false }
  if (0 === tag.length) { return true }
  if (REF_MAX < tag.length) { return false }
  return REF_TAG_RE.test(tag)
}

export const NAME_RULE =
  'a name starts with a letter or `@` and uses `[a-zA-Z0-9.~_-/]`, max 1024'

export const TAG_RULE = 'a tag uses `[a-zA-Z0-9.~_-]`, max 1024'
