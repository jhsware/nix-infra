// The shell commands that call `etcdctl` on a node.
import 'package:nix_infra/escape.dart';
import 'package:nix_infra/types.dart';

/// The command that runs `etcdctl` with [args] on the node [nodeName], with
/// the client certificate of that node. Each argument is quoted.
///
/// `etcdctl` can read an argument that starts with `-` as an option: check a
/// value that stands alone with `checkOperand`.
String etcdctlCommand(String nodeName, List<String> args) {
  final cert = '/root/certs/$nodeName-client-tls';
  return [
    'export ETCDCTL_DIAL_TIMEOUT=3s',
    'export ETCDCTL_CACERT=/root/certs/ca-chain.cert.pem',
    'export ETCDCTL_CERT=${shellQuote('$cert.cert.pem', what: 'node name')}',
    'export ETCDCTL_KEY=${shellQuote('$cert.key.pem', what: 'node name')}',
    'export ETCDCTL_API=3',
    shellCommand(['etcdctl', ...args]),
  ].join('\n');
}

/// The option of `etcdctl` that names the etcd server on [ctrlNode].
String etcdEndpointOption(ClusterNode ctrlNode) {
  final address = checkHost(
      ctrlNode.ipAddr, 'the address of ${quoteForMessage(ctrlNode.name)}');
  return '--endpoints=https://$address:2379';
}
