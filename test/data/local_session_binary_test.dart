import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tinydesk/data/local_session.dart';

ProcessResult _ok(String stdout) => ProcessResult(0, 0, stdout, '');

bool _isLoginLookup(String executable, List<String> args) =>
    (executable == '/bin/zsh' || executable == '/bin/bash') &&
    args.length == 2 &&
    args[0] == '-lc' &&
    args[1] == 'command -v opencode';

bool _isFirstCandidateProbe(String executable, List<String> args) =>
    executable == '/bin/sh' &&
    args.length == 2 &&
    args[0] == '-c' &&
    args[1].contains('"opencode"');

void main() {
  group('resolveLocalOpencodeBinary', () {
    test('finds the npm package binary when the bin symlink is missing', () async {
      const npmBinary =
          '/home/u/.npm-global/lib/node_modules/@opencode/cli/bin/opencode.exe';
      final binary = await resolveLocalOpencodeBinary((executable, args) async {
        final command = args.join(' ');
        if (command.contains('command -v') && command.contains(npmBinary)) {
          return _ok('$npmBinary\n');
        }
        return _ok('');
      }, home: '/home/u');

      expect(binary, npmBinary);
    });

    test('retries after a miss while an upgrade swaps the CLI', () async {
      var failedRounds = 0;
      final binary = await resolveLocalOpencodeBinary(
        (executable, args) async {
          if (_isLoginLookup(executable, args) && failedRounds >= 1) {
            return _ok('/home/u/.npm-global/bin/opencode\n');
          }
          if (_isFirstCandidateProbe(executable, args)) failedRounds++;
          return _ok('');
        },
        home: '/home/u',
        attempts: 2,
        retryDelay: Duration.zero,
      );

      expect(binary, '/home/u/.npm-global/bin/opencode');
      expect(failedRounds, 1);
    });

    test('gives up after the attempt budget', () async {
      var lookups = 0;
      final binary = await resolveLocalOpencodeBinary(
        (executable, args) async {
          if (_isFirstCandidateProbe(executable, args)) lookups++;
          return _ok('');
        },
        home: '/home/u',
        attempts: 3,
        retryDelay: Duration.zero,
      );

      expect(binary, isNull);
      expect(lookups, 3);
    });
  });
}
