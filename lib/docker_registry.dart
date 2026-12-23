import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:nix_infra/escape.dart';
import 'package:nix_infra/helpers.dart';
import 'package:nix_infra/ssh_identity.dart';
import 'package:nix_infra/types.dart';

final _ociConfigPath = RegExp(r'^blobs/sha256/([0-9a-f]{12,64})$');

/// The id of the first image in [manifestJson], the `manifest.json` of the
/// image archive [file]: its first 12 hexadecimal characters.
///
/// The text comes from a file that anyone can have made, and the id goes into
/// a command on the registry node. Throws an [Exception] that names [file]
/// when it does not have the form that `docker save` writes:
/// `[{"Config": "blobs/sha256/<id>", ...}]`, with an id of 12 to 64
/// characters `0-9a-f`.
// tar -ztvf app-pod.tar.gz
// tar -O -xf app-pod.tar.gz manifest.json
// https://blog.quarkslab.com/digging-into-the-oci-image-specification.html
String imageIdOfManifest(String manifestJson, {required String file}) {
  Object? manifest;
  try {
    manifest = jsonDecode(manifestJson);
  } on FormatException {
    // Refused below. The text of the error quotes the file: not passed on.
  }
  if (manifest case [{'Config': final String config}, ...]) {
    final id = _ociConfigPath.firstMatch(config)?[1];
    if (id != null) return id.substring(0, 12);
  }
  throw Exception('The image archive ${jsonEncode(file)} cannot be used: its '
      'manifest.json does not name an image as "blobs/sha256/<id>" with an '
      'id of 12 to 64 hexadecimal characters.');
}

/// The id of the image in the archive [file]. Nothing is unpacked to disk.
Future<String> _readImageId(String file) async {
  // An absolute path: `tar` reads `-` as stdin, and GNU tar reads `a:b` as
  // the file `b` on the host `a`.
  final result = await Process.run(
      'tar', ['-O', '-xf', File(file).absolute.path, 'manifest.json'],
      stdoutEncoding: const Utf8Codec(allowMalformed: true));
  if (result.exitCode != 0) {
    throw Exception('Cannot read manifest.json of the image archive '
        '${jsonEncode(file)}:\n${'${result.stderr}'.trim()}');
  }
  return imageIdOfManifest(result.stdout as String, file: file);
}

/// `$(...)` that gives the image [imageId] in a command on the node.
String _imageOnNode(String imageId) => '\$(podman images '
    '--format ${shellQuote('{{.ID}}')} ${shellQuote(imageId)})';

/// The command on the registry node that pushes the loaded image [imageId]
/// to the registry at [registryIp] as `apps/<name>`, with the tags `latest`
/// and [tag].
String pushImageCommand(
  String imageId, {
  required String registryIp,
  required String name,
  required String tag,
}) {
  String push(String tag) {
    final reference =
        shellQuote('$registryIp:5000/apps/$name:$tag', what: 'image name');
    return 'podman push ${_imageOnNode(imageId)} $reference';
  }

  return '${push('latest')} && ${push(tag)}';
}

/// The command on the registry node that removes the loaded image [imageId]
/// again. The registry keeps its copy.
String removeImageCommand(String imageId) =>
    'podman rmi ${_imageOnNode(imageId)}';

/// The command on the registry node that lists the images in the registry at
/// [registryIp].
String searchImagesCommand(String registryIp) =>
    'docker search ${shellQuote('$registryIp:5000/')}';

/// The overlay address of [registryNode] in [overlayMeshIps] (addresses by
/// node name, read from etcd).
///
/// Throws when it has none, or when it is not an IP address.
String registryOverlayIp(
    Map<String, String> overlayMeshIps, ClusterNode registryNode) {
  final address = overlayMeshIps[registryNode.name];
  if (address == null) {
    throw Exception(
        'The registry node ${registryNode.name} has no overlay address');
  }
  return checkIpAddress(
      address, 'the overlay address of ${jsonEncode(registryNode.name)}');
}

/// Runs [command] on [node] and returns its output. Its stderr is shown as
/// it arrives. Throws when it fails; [step] says what failed.
Future<String> _runStep(
    SshCommand ssh, ClusterNode node, String step, String command,
    {Stream<List<int>>? stdin}) async {
  final output = StringBuffer();
  final exitCode = await ssh.run(command,
      stdin: stdin, onStdout: output.write, onStderr: stderr.write);
  if (exitCode != 0) {
    throw Exception('$step failed on ${node.name} (exit $exitCode)');
  }
  return '$output';
}

Future<void> publishImageToRegistry(
  Directory workingDir,
  Iterable<ClusterNode> cluster,
  ClusterNode registryNode, {
  required String file,
  required String name,
  required String tag,
  bool useLocalhost = false,
  bool debug = false,
}) async {
  // Everything is checked before a node is contacted.
  checkNoControlChars(name, 'image name');
  checkNoControlChars(tag, 'image tag');
  final imageId = await _readImageId(file);

  final registryIp = useLocalhost
      ? '127.0.0.1'
      : registryOverlayIp(
          await getOverlayMeshIps(workingDir, cluster), registryNode);

  // TODO: Use podman if available, fallback to docker
  await withSshCommand(workingDir, registryNode, (ssh) async {
    if (debug) echo('Uploading image...');
    await _runStep(ssh, registryNode, 'Loading the image', 'podman load',
        stdin: File(file).openRead());

    echo('Registry IP: $registryIp');
    if (debug) echo('Pushing image to registry...');

    // After loading the image, push it to the local registry
    final pushed = await _runStep(
        ssh,
        registryNode,
        'Pushing the image to the registry',
        pushImageCommand(imageId,
            registryIp: registryIp, name: name, tag: tag));
    if (debug) echo(pushed);

    await _runStep(ssh, registryNode, 'Removing the loaded image',
        removeImageCommand(imageId));

    echo('Published $imageId in registry on ${registryNode.name}');
  });
}

Future<void> listImagesInRegistry(
  Directory workingDir,
  Iterable<ClusterNode> cluster,
  ClusterNode registryNode,
) async {
  final registryIp = registryOverlayIp(
      await getOverlayMeshIps(workingDir, cluster), registryNode);
  // TODO: Use podman if available, fallback to docker
  await withSshCommand(workingDir, registryNode, (ssh) async {
    echo('Registry IP: $registryIp');
    print(await _runStep(ssh, registryNode, 'Listing the images',
        searchImagesCommand(registryIp)));
  });
}
// API: https://docker-docs.uclv.cu/registry/spec/api/
// curl -k http://10.10.93.0:5000/v2/_catalog
// curl -s  -w "%{http_code}" -H "Accept: application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json" http://10.10.93.0:5000/v2/apps/memcached/manifests/latest
// curl -s  -w "%{http_code}" -H "Accept: application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json" http://10.10.93.0:5000/v2/apps/memcached/tags/list
// podman search 10.10.93.0:5000/apps/memcached
// podman pull 10.10.93.0:5000/apps/memcached:latest