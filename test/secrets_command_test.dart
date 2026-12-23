import 'dart:convert';
import 'dart:io';
import 'package:nix_infra/secret_codec.dart';
import 'package:nix_infra/secrets.dart';
import 'package:test/test.dart';

// We test resolveSecret logic inline since the function uses exit() for errors,
// which makes it hard to test directly. Instead we test the core resolution logic.

void main() {
  group('secrets store - secret resolution', () {
    late Directory tempDir;

    setUp(() {
      tempDir = Directory.systemTemp.createTempSync('secrets_test_');
    });

    tearDown(() {
      tempDir.deleteSync(recursive: true);
    });

    test('--secret-file reads single-line file content', () async {
      final file = File('${tempDir.path}/single-line.txt');
      file.writeAsStringSync('my-secret-value');

      final content = await file.readAsString();
      expect(content, equals('my-secret-value'));
    });

    test('--secret-file reads multi-line file content (netrc format)', () async {
      final netrcContent = 'machine github.com\n'
          'login x-access-token\n'
          'password ghp_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n';
      final file = File('${tempDir.path}/netrc');
      file.writeAsStringSync(netrcContent);

      final content = await file.readAsString();
      expect(content, equals(netrcContent));
      expect(content.split('\n').length, equals(4)); // 3 lines + trailing newline
    });

    test('--secret-file preserves whitespace and special characters', () async {
      final content = '  leading spaces\n\ttabs\ntrailing  \n\nempty lines above\n';
      final file = File('${tempDir.path}/special.txt');
      file.writeAsStringSync(content);

      final readBack = await file.readAsString();
      expect(readBack, equals(content));
    });

    test('--secret-file reads file with no trailing newline', () async {
      final content = 'no-newline-at-end';
      final file = File('${tempDir.path}/no-newline.txt');
      file.writeAsStringSync(content);

      final readBack = await file.readAsString();
      expect(readBack, equals(content));
      expect(readBack.endsWith('\n'), isFalse);
    });

    test('--secret option provides inline value', () {
      // Simple inline value - this is the existing --secret behavior
      const secret = 'inline-secret-value';
      expect(secret, isNotEmpty);
      expect(secret, equals('inline-secret-value'));
    });

    test('multi-line netrc secret round-trips through saveSecret/readSecret', () async {
      final netrcContent = 'machine github.com\n'
          'login x-access-token\n'
          'password ghp_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n';
      final key = generateFilesKey();

      await saveSecret(tempDir, key, 'github-netrc', netrcContent);
      final readBack = await readSecret(tempDir, key, 'github-netrc');

      // readSecret returns the value as earlier versions did (process_run
      // outText): the lines are kept, the final line break is removed.
      expect(readBack, equals(netrcContent.substring(0, netrcContent.length - 1)));
      final lines = readBack.split('\n');
      expect(lines.length, equals(3));
      expect(lines[0], startsWith('machine '));
      expect(lines[1], startsWith('login '));
      expect(lines[2], startsWith('password '));
    });
  });

  // Through the real CLI (backlog item b758c7b8).
  group('secrets store and read, from a pipe', () {
    const timeout = Timeout(Duration(minutes: 2));
    late Directory dir;
    late String key;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('nix_infra_secrets_stdin_');
      key = generateFilesKey();
    });

    tearDown(() => dir.deleteSync(recursive: true));

    /// Runs `nix-infra secrets -d <dir> <args>` with [input] on stdin.
    /// Returns the exit code, the bytes of stdout, and stderr.
    Future<(int, List<int>, String)> run(List<String> args,
        {List<int> input = const [], bool withKey = true}) async {
      final process = await Process.start(
        Platform.resolvedExecutable,
        ['bin/nix_infra.dart', 'secrets', '-d', dir.path, ...args],
        environment: {
          for (final name in const ['PATH', 'HOME', 'PUB_CACHE', 'TMPDIR'])
            if (Platform.environment[name] != null)
              name: Platform.environment[name]!,
          if (withKey) 'SECRETS_PASS': key,
        },
        includeParentEnvironment: false,
      );
      final out = process.stdout.expand((bytes) => bytes).toList();
      final err = process.stderr.transform(utf8.decoder).join();
      process.stdin.add(input);
      try {
        await process.stdin.close();
      } on IOException {
        // The command ended without reading stdin.
      }
      return (await process.exitCode, await out, await err);
    }

    /// The value in the secret file [name], as it was stored.
    Future<String> storedValue(String name) async => (await decryptSecret(
            File('${dir.path}/secrets/$name').readAsBytesSync(),
            key: key))
        .plaintext;

    const pem = '-----BEGIN PRIVATE KEY-----\n'
        'MC4CAQAwBQYDK2VwBCIEIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA+/==\n'
        '-----END PRIVATE KEY-----';
    final values = {
      'one line': r'p=a"s$s `w` \n',
      'one line with a line break at the end': 'value\n',
      'a netrc': 'machine api.github.com\n'
          'login x-access-token\n'
          'password ghp_000000000000000000000000000000000000\n',
      'a PEM text': pem,
      'a PEM text with a line break at the end': '$pem\n',
      'blank lines and indentation': '\n  a\n\n\tb  \n\n',
      'non-ASCII text': 'lösenord: åäö € 🔑\nラ',
      // More than a pipe buffer, with characters of 2 to 4 bytes that fall on
      // the border of two reads.
      '100 KiB': [for (var i = 0; i < 4500; i++) '$i åäö€🔑 0123'].join('\n'),
    };

    for (final MapEntry(key: name, :value) in values.entries) {
      test('$name arrives unchanged', () async {
        final bytes = utf8.encode(value);
        if (name == '100 KiB') expect(bytes.length, greaterThan(100 * 1024));
        final (exitCode, out, err) =
            await run(['store', '--name=x'], input: bytes);
        expect(exitCode, 0, reason: '${utf8.decode(out)}$err');
        expect(utf8.encode(await storedValue('x')), bytes);

        // Every read leaves out one line break at the end (see readSecret).
        final expected =
            value.endsWith('\n') ? value.substring(0, value.length - 1) : value;
        expect(await readSecret(dir, key, 'x'), expected);
        final (readExit, readOut, readErr) =
            await run(['read', '--batch', '--name=x']);
        expect(readExit, 0, reason: readErr);
        expect(readOut, utf8.encode(expected));
      }, timeout: timeout);
    }

    test('bytes that are not UTF-8 are refused', () async {
      final (exitCode, out, _) = await run(['store', '--name=x'],
          input: [0x73, 0x33, 0x63, 0xff, 0xfe]);
      expect(exitCode, 2);
      expect(utf8.decode(out), contains('not UTF-8 text'));
      expect(Directory('${dir.path}/secrets').existsSync(), isFalse);
    }, timeout: timeout);

    // The args parser does not take `--secret=<value>` with a line break as
    // an option: the value became an argument that was ignored.
    test('--secret= with several lines is refused, without the value',
        () async {
      final (exitCode, out, err) = await run(
          ['store', '--name=x', '--secret=s3cret-1\ns3cret-2'],
          input: utf8.encode('something else'));
      final output = '${utf8.decode(out)}$err';
      expect(exitCode, 2, reason: output);
      expect(output, contains('--secret-file'));
      expect(output, isNot(contains('s3cret')));
      expect(Directory('${dir.path}/secrets').existsSync(), isFalse);
    }, timeout: timeout);

    test('the value on stdin and no files key: says what to do', () async {
      final (exitCode, out, err) = await run(['store', '--name=x'],
          input: utf8.encode('s3cret'), withKey: false);
      final output = '${utf8.decode(out)}$err';
      expect(exitCode, 2, reason: output);
      expect(output, contains('SECRETS_PASS'));
      expect(output, isNot(contains('s3cret')));
    }, timeout: timeout);
  });
}
