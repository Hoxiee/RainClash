import 'dart:io';

Map<String, String> childEnvironment() {
  final environment = Map<String, String>.of(Platform.environment);
  for (final name in const [
    'GIT_DIR', // A hook or `git -C` wrapper exports its repository to children.
    'GIT_WORK_TREE',
    'GIT_INDEX_FILE',
    'GIT_COMMON_DIR',
    'GIT_OBJECT_DIRECTORY',
    'GIT_ALTERNATE_OBJECT_DIRECTORIES',
    'GIT_NAMESPACE',
    'GIT_PREFIX',
  ]) {
    environment.remove(name);
  }
  return environment;
}
