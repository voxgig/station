from voxgig_plugin import check_name, check_tag

# The joint ref grammar (§6.1) is plugin's: a name, then optionally `$`
# and a tag.
check_instance_name = check_name
check_instance_tag = check_tag

NAME_RULE = ('a name starts with a letter or `@` and uses '
             '`[a-zA-Z0-9.~_-/]`, max 1024')

TAG_RULE = 'a tag uses `[a-zA-Z0-9.~_-]`, max 1024'
