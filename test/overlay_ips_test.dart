// The overlay addresses of the nodes, read from what etcd on the control
// node returns (lib/helpers.dart). Every node can probably write that text.
import 'dart:io';

import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/types.dart';
import 'package:test/test.dart';

const _prefix = '/coreos.com/network/subnets';

ClusterNode _node(String name, String address) =>
    ClusterNode(name, address, 1, 'test-key');

final _cluster = [
  _node('etcd001', '192.0.2.1'),
  _node('worker001', '192.0.2.2'),
  _node('worker002', '2001:db8::2'),
];

/// The two lines of one subnet as `etcdctl get` prints them.
String _entry(String subnet, String publicIp) =>
    '$_prefix/$subnet\n'
    '{"PublicIP":"$publicIp","PublicIPv6":null,"BackendType":"vxlan",'
    '"BackendData":{"VNI":1,"VtepMAC":"aa:bb:cc:dd:ee:ff"}}\n';

void main() {
  late List<String> warnings;
  setUp(() => warnings = []);

  Map<String, String> parse(String etcdOutput) =>
      parseOverlayIps(etcdOutput, _cluster, warn: warnings.add);

  group('parseOverlayIps', () {
    test('gives the overlay address of each node', () {
      expect(
          parse('${_entry('10.10.93.0-24', '192.0.2.1')}'
              '${_entry('10.10.7.0-24', '192.0.2.2')}'),
          {'etcd001': '10.10.93.0', 'worker001': '10.10.7.0'});
      expect(warnings, isEmpty);
    });

    test('compares addresses, not their text', () {
      expect(parse(_entry('10.10.7.0-24', '2001:DB8:0::2')),
          {'worker002': '10.10.7.0'});
      expect(warnings, isEmpty);
    });

    test('an empty answer gives no addresses and no warning', () {
      expect(parse(''), isEmpty);
      expect(parse('\n\n'), isEmpty);
      expect(warnings, isEmpty);
    });

    test('skips an entry of an unknown node', () {
      expect(
          parse('${_entry('10.10.1.0-24', '203.0.113.9')}'
              '${_entry('10.10.7.0-24', '192.0.2.2')}'),
          {'worker001': '10.10.7.0'});
      expect(warnings.single, contains('no node has its PublicIP'));
      expect(warnings.single, contains('203.0.113.9'));
    });

    test('a host name as node address matches no entry', () {
      final cluster = [_node('worker001', 'worker001.example.com')];
      expect(
          parseOverlayIps(
              _entry('10.10.7.0-24', 'worker001.example.com'), cluster,
              warn: warnings.add),
          isEmpty);
      expect(warnings, hasLength(1));
    });

    for (final subnet in [
      '10.0.0.1";id;"-24',
      '../x-24',
      r'$(id)-24',
      '10.0.0.256-24',
      '10.0.0.1%eth0-24',
      '10.0.0.1',
      '10.0.0.1-24&fd00--0-64',
      '-24',
    ]) {
      test('skips the key $subnet', () {
        expect(
            parse('${_entry(subnet, '192.0.2.1')}'
                '${_entry('10.10.7.0-24', '192.0.2.2')}'),
            {'worker001': '10.10.7.0'});
        expect(warnings, hasLength(1));
      });
    }

    for (final value in [
      '{"PublicIP":',
      '{}',
      '[]',
      'null',
      '{"PublicIP":3232235521}',
      '{"PublicIP":null}',
      '{"PublicIP":"etcd001"}',
    ]) {
      test('skips the value $value', () {
        expect(
            parse('$_prefix/10.10.1.0-24\n$value\n'
                '${_entry('10.10.7.0-24', '192.0.2.2')}'),
            {'worker001': '10.10.7.0'});
        expect(warnings, hasLength(1));
      });
    }

    test('skips a key without a value and a value without a key', () {
      expect(
          parse('{"PublicIP":"192.0.2.1"}\n'
              '$_prefix/10.10.1.0-24\n'
              '${_entry('10.10.7.0-24', '192.0.2.2')}'
              '$_prefix/10.10.2.0-24\n'),
          {'worker001': '10.10.7.0'});
      expect(warnings, hasLength(3));
    });

    test('a warning holds no control characters', () {
      parse(_entry('\x1b[2J\x9b1m-24', '192.0.2.1'));
      expect(warnings.single, isNot(matches(RegExp(r'[\x00-\x1F\x7F-\x9F]'))));
    });

    test('the same address twice for a node is no error', () {
      expect(
          parse('${_entry('10.10.7.0-24', '192.0.2.2')}'
              '${_entry('10.10.7.0-25', '192.0.2.2')}'),
          {'worker001': '10.10.7.0'});
    });

    test('two addresses for a node stop the command', () {
      expect(
          () => parse('${_entry('10.10.7.0-24', '192.0.2.2')}'
              '${_entry('10.10.8.0-24', '192.0.2.2')}'),
          throwsA(isA<Exception>().having(
              (e) => '$e',
              'text',
              allOf(contains('worker001'), contains('10.10.7.0'),
                  contains('10.10.8.0')))));
    });

    test('one address for two nodes stops the command', () {
      expect(
          () => parse('${_entry('10.10.7.0-24', '192.0.2.2')}'
              '${_entry('10.10.7.0-24', '192.0.2.1')}'),
          throwsA(isA<Exception>().having((e) => '$e', 'text',
              allOf(contains('worker001'), contains('etcd001')))));
    });
  });

  test('getOverlayMeshIps names the control node that is missing', () {
    expect(
        getOverlayMeshIps(
            Directory.systemTemp, [_node('worker001', '192.0.2.2')]),
        throwsA(isA<Exception>()
            .having((e) => '$e', 'text', contains('no node "etcd001"'))));
  });

  test('overlaySubnetsCommand quotes the node name and checks the address',
      () {
    expect(overlaySubnetsCommand(_node(r'a$(id)', '192.0.2.1')),
        contains(r"ETCDCTL_CERT='/root/certs/a$(id)-client-tls.cert.pem'"));
    expect(() => overlaySubnetsCommand(_node('etcd001', '1.2.3.4; id')),
        throwsA(isA<Exception>()));
  });
}
