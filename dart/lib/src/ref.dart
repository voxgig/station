// The joint ref grammar (design 6.1), from typescript/src/ref.ts: dart
// takes no plugin dependency, so carries plugin's checkname and checktag.

import 'error.dart';
import 'profile.dart';

const NAME_RULE =
    'a name starts with a letter or `@` and uses `[a-zA-Z0-9.~_-/]`, max 1024';

const TAG_RULE = 'a tag uses `[a-zA-Z0-9.~_-]`, max 1024';

const int _refMax = 1024;

final RegExp _nameRe = RegExp(r'^[a-zA-Z@][a-zA-Z0-9.~_\-/]*$');
final RegExp _tagRe = RegExp(r'^[a-zA-Z0-9.~_-]+$');

bool checkInstanceName(dynamic name) {
  if (name is! String || name.isEmpty || _refMax < name.length) {
    return false;
  }
  return _nameRe.hasMatch(name);
}

// The empty tag is an ordinary tag: the single-instance case writes none.
bool checkInstanceTag(dynamic tag) {
  if (tag is! String) {
    return false;
  }
  if (tag.isEmpty) {
    return true;
  }
  return tag.length <= _refMax && _tagRe.hasMatch(tag);
}

String? _firstNonEmpty(dynamic v) => v is String && '' != v ? v : null;

dynamic _get(dynamic fopts, String key) => fopts is Map ? fopts[key] : null;

// The registry key of the instance an SDK of `api` binds as: an explicit
// `instance`, else the api with `as` as its tag, else the api itself.
String instanceRef(String api, [dynamic fopts]) {
  final explicit = _firstNonEmpty(_get(fopts, 'instance'));
  if (null != explicit) {
    return _checkref(_checkapi(api, explicit));
  }

  final as = _firstNonEmpty(_get(fopts, 'as'));
  // The bare fallback is a name, never a ref: a `$` in it is an invalid
  // name, not an implicit tag.
  if (null == as) {
    if (!checkInstanceName(api)) {
      throw StationError('station_instance_api',
          'invalid instance name "' + api + '": ' + NAME_RULE + ' (§6.1)');
    }
    return api;
  }

  return _checkref(as.contains(r'$') ? _checkapi(api, as) : api + r'$' + as);
}

// The ref nameable before construction; a bare `as` tag needs the api.
String? namedRef([dynamic fopts]) {
  final explicit = _firstNonEmpty(_get(fopts, 'instance'));
  if (null != explicit) {
    return _checkref(explicit);
  }
  final as = _firstNonEmpty(_get(fopts, 'as'));
  return null != as && as.contains(r'$') ? _checkref(as) : null;
}

// A trailing `$` (the empty tag) is never kept, so `stripe$` and `stripe`
// are one registry key rather than two.
String _checkref(String ref) {
  final cut = ref.indexOf(r'$');
  final name = -1 == cut ? ref : ref.substring(0, cut);
  final tag = -1 == cut ? '' : ref.substring(cut + 1);
  if (!checkInstanceName(name)) {
    throw StationError(
        'station_instance_api',
        'invalid instance name "' +
            name +
            '" in ref "' +
            ref +
            '": ' +
            NAME_RULE +
            ' (§6.1)');
  }
  if (!checkInstanceTag(tag)) {
    throw StationError(
        'station_instance_api',
        'invalid instance tag "' +
            tag +
            '" in ref "' +
            ref +
            '": ' +
            TAG_RULE +
            ' (§6.1)');
  }
  return '' == tag ? name : ref;
}

String _checkapi(String api, String ref) {
  if (refapi(ref) != api) {
    throw StationError(
        'station_instance_api',
        'instance "' +
            ref +
            '" names api "' +
            refapi(ref) +
            '", but the SDK passed is api "' +
            api +
            '"; `as` is a tag, not a free name (§6.1)');
  }
  return ref;
}
