// Generates a synthetic injectable target package with [N] services, each in
// its own file (so each becomes a distinct import URL in the generated
// .config.dart -> N distinct hash buckets for HashedAllocator to allocate).
//
// Usage: dart run gen_project.dart <N> <outDir> <injectablePath> <generatorPath>
import 'dart:io';

void main(List<String> args) {
  if (args.length < 4) {
    stderr.writeln('usage: gen_project.dart <N> <outDir> '
        '<injectablePath> <generatorPath>');
    exit(64);
  }
  final n = int.parse(args[0]);
  final out = Directory(args[1]);
  final injectablePath = args[2];
  final generatorPath = args[3];

  if (out.existsSync()) out.deleteSync(recursive: true);
  out.createSync(recursive: true);

  File('${out.path}/pubspec.yaml').writeAsStringSync('''
name: bench_target
description: synthetic injectable target ($n services)
publish_to: none
environment:
  sdk: ">=3.8.0 <4.0.0"
dependencies:
  get_it: ^8.0.0
  injectable:
    path: $injectablePath
dev_dependencies:
  build_runner: ^2.10.4
  injectable_generator:
    path: $generatorPath
dependency_overrides:
  injectable:
    path: $injectablePath
  injectable_generator:
    path: $generatorPath
''');

  final servicesDir = Directory('${out.path}/lib/services')
    ..createSync(recursive: true);
  for (var i = 0; i < n; i++) {
    File('${servicesDir.path}/service_$i.dart').writeAsStringSync('''
import 'package:injectable/injectable.dart';

@injectable
class Service$i {
  const Service$i();
}
''');
  }

  final buf = StringBuffer()
    ..writeln("import 'package:get_it/get_it.dart';")
    ..writeln("import 'package:injectable/injectable.dart';")
    ..writeln("import 'injection.config.dart';")
    ..writeln()
    ..writeln('final getIt = GetIt.instance;')
    ..writeln()
    ..writeln('@InjectableInit()')
    ..writeln('void configureDependencies() => getIt.init();');
  File('${out.path}/lib/injection.dart').writeAsStringSync(buf.toString());

  stdout.writeln('generated $n services in ${out.path}');
}
