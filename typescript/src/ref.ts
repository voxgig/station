
import { checkname, checktag } from '@voxgig/plugin'

// The joint ref grammar (§6.1) is plugin's: a name, then optionally `$`
// and a tag.
export const checkInstanceName = checkname
export const checkInstanceTag = checktag

export const NAME_RULE =
  'a name starts with a letter or `@` and uses `[a-zA-Z0-9.~_-/]`, max 1024'

export const TAG_RULE = 'a tag uses `[a-zA-Z0-9.~_-]`, max 1024'
