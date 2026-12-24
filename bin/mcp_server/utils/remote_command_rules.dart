// What a caller of the MCP tool `remote-command` may run: one rule for each
// program. Whatever a rule does not name is refused.
//
// The commands run as root. Before you add a program or an option, read its
// manual page. A rule must not let the program
// - write a file or change the state of the machine;
// - start another program;
// - read the content of a file that the caller chooses (only `cat` and
//   `tail` do, below `readableFolders`), or the environment of a process
//   (`systemctl show` has its own parser and shows what a unit is given);
// - run without end, or take memory without a bound;
// - open a device, or name a network device that does not exist (the kernel
//   then loads a module with that name).
// Leave the program out when that is not certain. Left out so far, and why:
// - env, find, strace, ltrace, perf: they start other programs
// - mount, iptables, fdisk, nix-prefetch-url: they change the machine
// - echo, jobs, ulimit: no use here
// - htop, iotop, iftop, nethogs, tcpdump: they do not end by themselves
// - sar: starts `sadc`, which writes data files; use vmstat, iostat, mpstat
// - lshw: probes the hardware, and its options have no standard form
// - file: shows parts of the content of any file; use stat or ls
// - traceroute: sends to every machine on the way; use ping
import 'package:nix_infra/escape.dart';

import 'strict_command.dart';

/// `cat` and `tail` read files below these folders only. The real path is
/// checked on the node.
const readableFolders = ['/etc/nixos', '/var/log'];

/// The files outside of [readableFolders] that `cat` and `tail` read. The
/// kernel makes them, so they need no check of the real path.
const readableFiles = [
  '/proc/cpuinfo',
  '/proc/meminfo',
  '/proc/loadavg',
  '/proc/mounts',
  '/proc/pressure/cpu',
  '/proc/pressure/io',
  '/proc/pressure/irq',
  '/proc/pressure/memory',
];

/// Checks the words of a command that are not options, and throws a
/// [StrictCommandException] when one is not allowed.
typedef OperandCheck = void Function(List<String> operands);

/// What one program may be given.
class CommandRule {
  const CommandRule({
    this.options = const [],
    this.refused = const {},
    this.required = const {},
    this.spellings = const {},
    this.sentAs = const {},
    this.operands = _noOperands,
    this.readsFiles = false,
    this.opensFiles = false,
    this.devices,
    this.home,
    this.limitsMemory = false,
  });

  final List<OptionSpec> options;

  /// The reason for refused options that a caller may expect.
  final Map<String, String> refused;

  /// Options that must be there, and how to write them.
  final Map<String, String> required;

  /// Other spellings of options that [checkOptions] cannot read, such as
  /// `-br` (one dash, several letters), and the names to read instead.
  final Map<String, String> spellings;

  /// Options that are sent to the program under another name; one with a
  /// value as `<name>=<value>`.
  final Map<String, String> sentAs;

  final OperandCheck operands;

  /// Whether the operands are files whose content is shown, so that the real
  /// path must be checked on the node.
  final bool readsFiles;

  /// Whether the program opens its operands without showing the content. It
  /// then gets files and folders only: to open a device can start something
  /// (`/dev/watchdog` restarts the machine).
  final bool opensFiles;

  /// The network devices that the operands name, which must exist on the node.
  final List<String> Function(List<String> operands)? devices;

  /// The value of HOME for the program, when it is not that of root.
  final String? home;

  /// Whether the caller can make the program take very much memory, so that
  /// it gets a limit.
  final bool limitsMemory;
}

const _endless = 'it does not end';
const _changes = 'it changes the machine';
const _otherFile = 'it reads a file of the caller\'s choice';
const _writesFile = 'it writes a file';

/// The rule of each allowed program. `systemctl` and `journalctl` are allowed
/// as well; they have their own parsers.
final Map<String, CommandRule> remoteCommandRules = {
  // System information
  'uname': const CommandRule(options: [
    OptionSpec.flag(['-a', '--all']),
    OptionSpec.flag(['-s', '--kernel-name']),
    OptionSpec.flag(['-n', '--nodename']),
    OptionSpec.flag(['-r', '--kernel-release']),
    OptionSpec.flag(['-v', '--kernel-version']),
    OptionSpec.flag(['-m', '--machine']),
    OptionSpec.flag(['-o', '--operating-system']),
  ]),
  'hostnamectl': CommandRule(operands: (operands) {
    if (operands.length > 1 || operands.any((word) => word != 'status')) {
      throw const StrictCommandException('Only "hostnamectl status" is '
          'allowed');
    }
  }),
  'uptime': const CommandRule(options: [
    OptionSpec.flag(['-p', '--pretty']),
    OptionSpec.flag(['-s', '--since']),
  ]),
  // `who FILE` reads another file.
  'who': const CommandRule(options: [
    OptionSpec.flag(['-a', '--all']),
    OptionSpec.flag(['-b', '--boot']),
    OptionSpec.flag(['-H', '--heading']),
    OptionSpec.flag(['-q', '--count']),
    OptionSpec.flag(['-r', '--runlevel']),
    OptionSpec.flag(['-u', '--users']),
  ]),
  'w': CommandRule(
    options: const [
      OptionSpec.flag(['-h', '--no-header']),
      OptionSpec.flag(['-i', '--ip-addr']),
      OptionSpec.flag(['-s', '--short']),
    ],
    operands: _matching(_user, 'a user name', max: 1),
  ),
  'last': CommandRule(
    options: const [
      OptionSpec.value(['-n', '--limit'], pattern: _number),
      OptionSpec.flag(['-a', '--hostlast']),
      OptionSpec.flag(['-F', '--fulltimes']),
      OptionSpec.flag(['-i', '--ip']),
      OptionSpec.flag(['-w', '--fullnames']),
      OptionSpec.flag(['-x', '--system']),
    ],
    refused: const {'-f': _otherFile, '--file': _otherFile},
    operands: _matching(_user, 'a user name', max: 1),
  ),
  'id': CommandRule(
    options: const [
      OptionSpec.flag(['-u', '--user']),
      OptionSpec.flag(['-g', '--group']),
      OptionSpec.flag(['-G', '--groups']),
      OptionSpec.flag(['-n', '--name']),
      OptionSpec.flag(['-r', '--real']),
    ],
    operands: _matching(_user, 'a user name', max: 1),
  ),
  'whoami': const CommandRule(),
  'printenv': CommandRule(
      operands: _matching('[A-Za-z_][A-Za-z0-9_]*', 'a variable name')),

  // Processes
  'ps': CommandRule(
    options: const [
      OptionSpec.flag(['-A']),
      OptionSpec.flag(['-e']),
      OptionSpec.flag(['-f']),
      OptionSpec.flag(['-F']),
      OptionSpec.flag(['-H']),
      OptionSpec.flag(['-l']),
      OptionSpec.flag(['-L']),
      OptionSpec.flag(['-T']),
      OptionSpec.flag(['-w']),
      OptionSpec.flag(['--forest']),
      OptionSpec.flag(['--no-headers']),
      OptionSpec.value(['-o', '--format'], pattern: _psColumns),
      OptionSpec.value(['-p', '--pid'], pattern: _numbers),
      OptionSpec.value(['--ppid'], pattern: _numbers),
      OptionSpec.value(['-u', '--user'], pattern: _names),
      OptionSpec.value(['--sort'], pattern: _psSort),
    ],
    refused: const {'-C': 'use pgrep -a, or ps -A'},
    // When ps cannot read its options (such as `-u` with an unknown user), it
    // reads all words again as BSD options, and there `e` shows the
    // environment of each process, which can hold secrets. So no word may
    // have an `e` for that second reading: `-A` is the same as `-e`, and a
    // value is only sent in the long form, `--user=<value>`.
    sentAs: const {
      '-e': '-A',
      '-o': '--format',
      '-p': '--pid',
      '-u': '--user',
    },
    // BSD options, such as in `ps aux`. Without `e` (the environment) and the
    // letters that take a value.
    operands: _matching(
        '[aflruwxj]+', 'a group of the BSD options a, f, j, l, r, u, w, x',
        max: 1),
  ),
  'top': const CommandRule(
    options: [
      OptionSpec.flag(['-b']),
      OptionSpec.value(['-n'], pattern: '[1-3]'),
      OptionSpec.value(['-d'], pattern: '[1-5]'),
      OptionSpec.flag(['-c']),
      OptionSpec.flag(['-H']),
      OptionSpec.flag(['-i']),
      OptionSpec.value(['-o'], pattern: r'[+-]?[A-Za-z%+]+'),
      OptionSpec.value(['-p'], pattern: _numbers),
      OptionSpec.value(['-u'], pattern: _user),
      OptionSpec.optionalValue(['-w'], r'\d{1,3}'),
    ],
    required: {'-b': '-b', '-n': '-n <1 to 3>'},
    // top makes the folder ~/.config/procps. It cannot below /proc.
    home: '/proc',
  ),
  'pgrep': CommandRule(
    options: const [
      OptionSpec.flag(['-a', '--list-full']),
      OptionSpec.flag(['-c', '--count']),
      OptionSpec.flag(['-f', '--full']),
      OptionSpec.flag(['-i', '--ignore-case']),
      OptionSpec.flag(['-l', '--list-name']),
      OptionSpec.flag(['-n', '--newest']),
      OptionSpec.flag(['-o', '--oldest']),
      OptionSpec.flag(['-x', '--exact']),
      OptionSpec.value(['-P', '--parent'], pattern: _numbers),
      OptionSpec.value(['-u', '--euid'], pattern: _names),
    ],
    // Repeats of repeats, such as a{30000}{30000} or a++++++++++++, take
    // very much memory: each one copies the pattern before it.
    operands: _matching(r'(?!.*[+*?]{2})[^{}]+',
        'one pattern without { and }, and without two of + * ? in a row',
        max: 1),
    limitsMemory: true,
  ),
  'pstree': CommandRule(
    options: const [
      OptionSpec.flag(['-a', '--arguments']),
      OptionSpec.flag(['-c', '--compact-not']),
      OptionSpec.flag(['-l', '--long']),
      OptionSpec.flag(['-n', '--numeric-sort']),
      OptionSpec.flag(['-p', '--show-pids']),
      OptionSpec.flag(['-s', '--show-parents']),
      OptionSpec.flag(['-T', '--hide-threads']),
      OptionSpec.flag(['-u', '--uid-changes']),
    ],
    operands: _matching(_user, 'a process id or a user name', max: 1),
  ),

  // Memory and CPU
  'free': const CommandRule(
    options: [
      OptionSpec.flag(['-b', '--bytes']),
      OptionSpec.flag(['-k', '--kibi']),
      OptionSpec.flag(['-m', '--mebi']),
      OptionSpec.flag(['-g', '--gibi']),
      OptionSpec.flag(['-h', '--human']),
      OptionSpec.flag(['-l', '--lohi']),
      OptionSpec.flag(['-t', '--total']),
      OptionSpec.flag(['-w', '--wide']),
    ],
    refused: {'-s': _endless, '--seconds': _endless},
  ),
  'vmstat': const CommandRule(
    options: [
      OptionSpec.flag(['-a', '--active']),
      OptionSpec.flag(['-d', '--disk']),
      OptionSpec.flag(['-s', '--stats']),
      OptionSpec.flag(['-t', '--timestamp']),
      OptionSpec.flag(['-w', '--wide']),
    ],
    operands: _rounds,
  ),
  'iostat': const CommandRule(
    options: [
      OptionSpec.flag(['-c']),
      OptionSpec.flag(['-d']),
      OptionSpec.flag(['-h']),
      OptionSpec.flag(['-k']),
      OptionSpec.flag(['-m']),
      OptionSpec.flag(['-t']),
      OptionSpec.flag(['-x']),
      OptionSpec.flag(['-y']),
      OptionSpec.flag(['-z']),
    ],
    operands: _rounds,
  ),
  'mpstat': const CommandRule(
    options: [
      OptionSpec.flag(['-A']),
      OptionSpec.flag(['-u']),
      OptionSpec.value(['-P'], pattern: r'ALL|\d+(?:[,-]\d+)*'),
    ],
    operands: _rounds,
  ),
  'nproc': const CommandRule(options: [
    OptionSpec.flag(['--all']),
  ]),

  // Disk and storage
  'df': CommandRule(
    options: const [
      OptionSpec.flag(['-a', '--all']),
      OptionSpec.flag(['-h', '--human-readable']),
      OptionSpec.flag(['-H', '--si']),
      OptionSpec.flag(['-i', '--inodes']),
      OptionSpec.flag(['-k']),
      OptionSpec.flag(['-l', '--local']),
      OptionSpec.flag(['-m']),
      OptionSpec.flag(['-P', '--portability']),
      OptionSpec.flag(['-T', '--print-type']),
      OptionSpec.flag(['--total']),
      OptionSpec.value(['-t', '--type'], pattern: _name),
      OptionSpec.value(['-x', '--exclude-type'], pattern: _name),
    ],
    operands: _paths(),
    opensFiles: true,
  ),
  'du': CommandRule(
    options: const [
      OptionSpec.flag(['-a', '--all']),
      OptionSpec.flag(['-b', '--bytes']),
      OptionSpec.flag(['-c', '--total']),
      OptionSpec.flag(['-h', '--human-readable']),
      OptionSpec.flag(['-k']),
      OptionSpec.flag(['-m']),
      OptionSpec.flag(['-s', '--summarize']),
      OptionSpec.flag(['-x', '--one-file-system']),
      OptionSpec.flag(['--apparent-size']),
      OptionSpec.flag(['--inodes']),
      OptionSpec.value(['-d', '--max-depth'], pattern: _number),
    ],
    refused: const {
      '--files0-from': _otherFile,
      '-X': _otherFile,
      '--exclude-from': _otherFile,
    },
    operands: _paths(min: 1),
  ),
  'lsblk': CommandRule(
    options: const [
      OptionSpec.flag(['-a', '--all']),
      OptionSpec.flag(['-b', '--bytes']),
      OptionSpec.flag(['-d', '--nodeps']),
      OptionSpec.flag(['-f', '--fs']),
      OptionSpec.flag(['-J', '--json']),
      OptionSpec.flag(['-l', '--list']),
      OptionSpec.flag(['-m', '--perms']),
      OptionSpec.flag(['-n', '--noheadings']),
      OptionSpec.flag(['-O', '--output-all']),
      OptionSpec.flag(['-p', '--paths']),
      OptionSpec.flag(['-t', '--topology']),
      OptionSpec.value(['-o', '--output'], pattern: _columns),
    ],
    refused: const {'--sysroot': _otherFile},
    operands: _paths(),
  ),
  'findmnt': CommandRule(
    options: const [
      OptionSpec.flag(['-D', '--df']),
      OptionSpec.flag(['-J', '--json']),
      OptionSpec.flag(['-l', '--list']),
      OptionSpec.flag(['-n', '--noheadings']),
      OptionSpec.flag(['-r', '--raw']),
      OptionSpec.value(['-o', '--output'], pattern: _columns),
      OptionSpec.value(['-t', '--types'], pattern: _names),
    ],
    refused: const {
      '-p': _endless,
      '--poll': _endless,
      '-F': _otherFile,
      '--tab-file': _otherFile,
    },
    operands: _paths(max: 1),
  ),
  // No operands: `+r` repeats without end and `+m` writes a file.
  'lsof': const CommandRule(options: [
    OptionSpec.flag(['-a']),
    OptionSpec.flag(['-l']),
    OptionSpec.flag(['-n']),
    OptionSpec.flag(['-P']),
    OptionSpec.flag(['-t']),
    OptionSpec.flag(['-U']),
    OptionSpec.value(['-c'], pattern: _name),
    OptionSpec.optionalValue(
        ['-i'], r'[46]?(?:TCP|UDP|tcp|udp)?(?::\d+(?:[,-]\d+)*)?'),
    OptionSpec.value(['-p'], pattern: _numbers),
    OptionSpec.optionalValue(['-s'], r'(?:TCP|UDP|tcp|udp):[A-Za-z_,^]+'),
    OptionSpec.value(['-u'], pattern: _names),
  ], refused: {
    '-r': _endless,
    '-D': _writesFile,
  }),
  'fuser': CommandRule(
    options: const [
      OptionSpec.flag(['-m', '--mount']),
      OptionSpec.flag(['-u', '--user']),
      OptionSpec.flag(['-v', '--verbose']),
      // Not --namespace=<value>, which fuser does not know.
      OptionSpec.value(['-n'], pattern: 'file|tcp|udp'),
    ],
    refused: const {'-k': _changes, '--kill': _changes},
    operands: (operands) {
      if (operands.isEmpty) {
        throw const StrictCommandException(
            'Name an absolute path or a port such as 80/tcp');
      }
      for (final word in operands) {
        if (!RegExp(r'^\d+(?:/(?:tcp|udp))?$').hasMatch(word)) {
          checkAbsolutePath(word);
        }
      }
    },
  ),

  // Network
  'ip': const CommandRule(
    options: [
      OptionSpec.flag(['-4']),
      OptionSpec.flag(['-6']),
      OptionSpec.flag(['-d', '--details']),
      OptionSpec.flag(['-h', '--human-readable']),
      OptionSpec.flag(['-j', '--json']),
      OptionSpec.flag(['-o', '--oneline']),
      OptionSpec.flag(['-p', '--pretty']),
      OptionSpec.flag(['-s', '--stats']),
      OptionSpec.flag(['--brief']),
    ],
    refused: {
      '-b': 'it runs commands from a file; write --brief for the short form',
      '-n': 'it switches the network namespace',
      '-r': 'it asks a name server for each address',
    },
    spellings: {
      '-br': '--brief',
      '-brief': '--brief',
      '-details': '--details',
      '-json': '--json',
      '-oneline': '--oneline',
      '-stats': '--stats',
    },
    operands: _ipDevices,
    devices: _ipDevices,
  ),
  'ss': CommandRule(
    options: const [
      OptionSpec.flag(['-4', '--ipv4']),
      OptionSpec.flag(['-6', '--ipv6']),
      OptionSpec.flag(['-a', '--all']),
      OptionSpec.flag(['-e', '--extended']),
      OptionSpec.flag(['-H', '--no-header']),
      OptionSpec.flag(['-i', '--info']),
      OptionSpec.flag(['-l', '--listening']),
      OptionSpec.flag(['-m', '--memory']),
      OptionSpec.flag(['-n', '--numeric']),
      OptionSpec.flag(['-o', '--options']),
      OptionSpec.flag(['-O', '--oneline']),
      OptionSpec.flag(['-p', '--processes']),
      OptionSpec.flag(['-s', '--summary']),
      OptionSpec.flag(['-t', '--tcp']),
      OptionSpec.flag(['-u', '--udp']),
      OptionSpec.flag(['-w', '--raw']),
      OptionSpec.flag(['-x', '--unix']),
    ],
    refused: const {
      '-K': _changes,
      '--kill': _changes,
      '-D': _writesFile,
      '--diag': _writesFile,
      '-E': _endless,
      '--events': _endless,
      '-F': _otherFile,
      '--filter': _otherFile,
    },
    operands: _matching(_ssFilterWord,
        'a word of a filter such as state established or sport = :22 (each '
            'word on its own, not in quotes; no device and no host name)'),
  ),
  'netstat': const CommandRule(
    options: [
      OptionSpec.flag(['-4', '--inet']),
      OptionSpec.flag(['-6', '--inet6']),
      OptionSpec.flag(['-a', '--all']),
      OptionSpec.flag(['-e', '--extend']),
      OptionSpec.flag(['-i', '--interfaces']),
      OptionSpec.flag(['-l', '--listening']),
      OptionSpec.flag(['-n', '--numeric']),
      OptionSpec.flag(['-o', '--timers']),
      OptionSpec.flag(['-p', '--programs']),
      OptionSpec.flag(['-r', '--route']),
      OptionSpec.flag(['-s', '--statistics']),
      OptionSpec.flag(['-t', '--tcp']),
      OptionSpec.flag(['-u', '--udp']),
      OptionSpec.flag(['-w', '--raw']),
      OptionSpec.flag(['-x', '--unix']),
    ],
    refused: {'-c': _endless, '--continuous': _endless},
  ),
  'ping': CommandRule(
    options: const [
      OptionSpec.flag(['-4']),
      OptionSpec.flag(['-6']),
      OptionSpec.flag(['-n']),
      OptionSpec.flag(['-q']),
      OptionSpec.value(['-c'], pattern: '[1-9]|10'),
      OptionSpec.value(['-W'], pattern: '[1-9]|10'),
    ],
    refused: const {'-f': 'it floods the network'},
    required: const {'-c': '-c <1 to 10>'},
    operands: _oneHost,
  ),
  'nslookup': const CommandRule(operands: _oneHost),
  'dig': CommandRule(
    options: const [
      OptionSpec.flag(['-4']),
      OptionSpec.flag(['-6']),
      OptionSpec.value(['-t'], pattern: '[A-Za-z0-9]+'),
      OptionSpec.value(['-x'], pattern: '[0-9A-Fa-f:.]+'),
    ],
    refused: const {'-f': _otherFile, '-k': _otherFile},
    // Not `@server`: the question goes to the name servers of the node.
    operands: _matching(
        r'[A-Za-z0-9_.-]+|\+(?:short|noall|answer|stats|comments|tcp|dnssec)',
        'a name, a record type or one of +short, +noall, +answer, +stats, '
            '+comments, +tcp, +dnssec'),
  ),
  'arp': const CommandRule(
    options: [
      OptionSpec.flag(['-a', '--all']),
      OptionSpec.flag(['-e']),
      OptionSpec.flag(['-n', '--numeric']),
      OptionSpec.flag(['-v', '--verbose']),
    ],
    refused: {
      '-d': _changes,
      '--delete': _changes,
      '-s': _changes,
      '--set': _changes,
      '-f': _changes,
      '--file': _changes,
    },
  ),

  // Logs and files
  'dmesg': const CommandRule(
    options: [
      OptionSpec.flag(['-J', '--json']),
      OptionSpec.flag(['-k', '--kernel']),
      OptionSpec.flag(['-t', '--notime']),
      OptionSpec.flag(['-T', '--ctime']),
      OptionSpec.flag(['-u', '--userspace']),
      OptionSpec.flag(['-x', '--decode']),
      OptionSpec.value(['-f', '--facility'], pattern: '[a-z0-9,]+'),
      OptionSpec.value(['-l', '--level'], pattern: '[a-z,+]+'),
      OptionSpec.value(['--since']),
      OptionSpec.value(['--until']),
    ],
    refused: {
      '-C': _changes,
      '--clear': _changes,
      '-c': _changes,
      '--read-clear': _changes,
      '-D': _changes,
      '--console-off': _changes,
      '-E': _changes,
      '--console-on': _changes,
      '-n': _changes,
      '--console-level': _changes,
      '-w': _endless,
      '--follow': _endless,
      '-W': _endless,
      '--follow-new': _endless,
      '-F': _otherFile,
      '--file': _otherFile,
      '-H': 'it starts a pager',
      '--human': 'it starts a pager',
    },
  ),
  'cat': const CommandRule(
    options: [
      OptionSpec.flag(['-A', '--show-all']),
      OptionSpec.flag(['-b', '--number-nonblank']),
      OptionSpec.flag(['-n', '--number']),
      OptionSpec.flag(['-s', '--squeeze-blank']),
    ],
    operands: _readableFiles,
    readsFiles: true,
  ),
  'tail': const CommandRule(
    options: [
      // Not more: from a pipe, tail keeps what it will print in memory.
      OptionSpec.value(['-n', '--lines'], pattern: r'\+?\d{1,5}'),
      OptionSpec.value(['-c', '--bytes'], pattern: r'\+?\d{1,7}'),
      OptionSpec.flag(['-q', '--quiet']),
      OptionSpec.flag(['-v', '--verbose']),
    ],
    refused: {
      '-f': _endless,
      '-F': _endless,
      '--follow': _endless,
      '--retry': _endless,
      '--pid': _endless,
    },
    operands: _readableFiles,
    readsFiles: true,
  ),
  'ls': CommandRule(
    options: const [
      OptionSpec.flag(['-1']),
      OptionSpec.flag(['-a', '--all']),
      OptionSpec.flag(['-A', '--almost-all']),
      OptionSpec.flag(['-d', '--directory']),
      OptionSpec.flag(['-F', '--classify']),
      OptionSpec.flag(['-h', '--human-readable']),
      OptionSpec.flag(['-i', '--inode']),
      OptionSpec.flag(['-l']),
      OptionSpec.flag(['-L', '--dereference']),
      OptionSpec.flag(['-n', '--numeric-uid-gid']),
      OptionSpec.flag(['-r', '--reverse']),
      OptionSpec.flag(['-R', '--recursive']),
      OptionSpec.flag(['-s', '--size']),
      OptionSpec.flag(['-S']),
      OptionSpec.flag(['-t']),
    ],
    operands: _paths(),
  ),
  'locate': CommandRule(
    options: const [
      OptionSpec.flag(['-b', '--basename']),
      OptionSpec.flag(['-c', '--count']),
      OptionSpec.flag(['-i', '--ignore-case']),
      OptionSpec.value(['-l', '--limit'], pattern: _number),
    ],
    refused: const {'-d': _otherFile, '--database': _otherFile},
    operands: _matching('.+', 'a pattern', min: 1),
  ),
  'which': CommandRule(
    options: const [
      OptionSpec.flag(['-a', '--all']),
    ],
    operands: _matching(_name, 'the name of a program', min: 1),
  ),
  'whereis': CommandRule(
    options: const [
      OptionSpec.flag(['-b']),
      OptionSpec.flag(['-m']),
      OptionSpec.flag(['-s']),
    ],
    operands: _matching(_name, 'the name of a program', min: 1),
  ),
  'stat': CommandRule(
    options: const [
      OptionSpec.flag(['-f', '--file-system']),
      OptionSpec.flag(['-L', '--dereference']),
      OptionSpec.flag(['-t', '--terse']),
      OptionSpec.value(['-c', '--format']),
    ],
    operands: _paths(min: 1),
  ),
  'lsattr': CommandRule(
    options: const [
      OptionSpec.flag(['-a']),
      OptionSpec.flag(['-d']),
      OptionSpec.flag(['-l']),
      OptionSpec.flag(['-R']),
    ],
    operands: _paths(min: 1),
  ),

  // Hardware
  'lscpu': const CommandRule(
    options: [
      OptionSpec.flag(['-a', '--all']),
      OptionSpec.flag(['-b', '--online']),
      OptionSpec.flag(['-c', '--offline']),
      OptionSpec.flag(['-e', '--extended']),
      OptionSpec.flag(['-J', '--json']),
      OptionSpec.flag(['-p', '--parse']),
      OptionSpec.flag(['-x', '--hex']),
    ],
    refused: {'-s': _otherFile, '--sysroot': _otherFile},
  ),
  'lsmem': const CommandRule(
    options: [
      OptionSpec.flag(['-a', '--all']),
      OptionSpec.flag(['-b', '--bytes']),
      OptionSpec.flag(['-J', '--json']),
      OptionSpec.flag(['-n', '--noheadings']),
      OptionSpec.value(['-o', '--output'], pattern: _columns),
    ],
    refused: {'-s': _otherFile, '--sysroot': _otherFile},
  ),
  'lspci': const CommandRule(
    options: [
      OptionSpec.flag(['-D']),
      OptionSpec.flag(['-k']),
      OptionSpec.flag(['-m']),
      OptionSpec.flag(['-n']),
      OptionSpec.flag(['-t']),
      OptionSpec.flag(['-v']),
      OptionSpec.value(['-d'], pattern: _hardwareId),
      OptionSpec.value(['-s'], pattern: _hardwareId),
    ],
    refused: {
      '-F': _otherFile,
      '-i': _otherFile,
      '-p': _otherFile,
      '-Q': _writesFile,
      '-x': 'it can disturb some devices',
    },
  ),
  'lsusb': const CommandRule(
    options: [
      OptionSpec.flag(['-t', '--tree']),
      OptionSpec.value(['-d'], pattern: _hardwareId),
      OptionSpec.value(['-s'], pattern: _hardwareId),
    ],
  ),
  'dmidecode': const CommandRule(
    options: [
      OptionSpec.flag(['-q', '--quiet']),
      OptionSpec.value(['-s', '--string'], pattern: '[a-z-]+'),
      OptionSpec.value(['-t', '--type'], pattern: '[a-z0-9,]+'),
    ],
    refused: {
      '--dump-bin': _writesFile,
      '--from-dump': _otherFile,
      '-d': _otherFile,
      '--dev-mem': _otherFile,
    },
  ),
  'sensors': const CommandRule(
    options: [
      OptionSpec.flag(['-A', '--no-adapter']),
      OptionSpec.flag(['-f', '--fahrenheit']),
      OptionSpec.flag(['-j']),
      OptionSpec.flag(['-u']),
    ],
    refused: {
      '-s': _changes,
      '--set': _changes,
      '-c': _otherFile,
      '--config-file': _otherFile,
    },
  ),
};

// Patterns for a whole value.
const _number = r'\d{1,9}';
const _numbers = r'\d{1,9}(?:,\d{1,9})*';
const _name = r'[A-Za-z0-9_+][A-Za-z0-9._+-]*';
const _names = '$_name(?:,$_name)*';
const _user = '[A-Za-z0-9_][A-Za-z0-9._-]*';
const _columns = r'\+?[A-Za-z0-9:%_-]+(?:,[A-Za-z0-9:%_-]+)*';
const _hardwareId = '[0-9A-Fa-f:.*]+';

/// The columns of ps that a caller may ask for. A list, because newer
/// versions can have a column for the environment.
const _psColumn = '(?:%cpu|%mem|args|cgroup|cmd|comm|command|cputime|etime|'
    'etimes|gid|group|lstart|lwp|ni|nice|nlwp|pcpu|pgid|pid|pmem|ppid|pri|'
    'psr|rss|s|sid|size|start|start_time|stat|state|stime|tid|time|tt|tty|'
    'uid|unit|user|vsize|vsz|wchan)';
const _psColumns = '$_psColumn(?:,$_psColumn)*';
const _psSort = '[+-]?$_psColumn(?:,[+-]?$_psColumn)*';

void _noOperands(List<String> operands) {
  if (operands.isEmpty) return;
  throw StrictCommandException(
      'The word "${operands.first}" is not allowed: only options are');
}

/// From [min] to [max] operands that match the whole [pattern]. [what] names
/// an operand in the reason.
OperandCheck _matching(String pattern, String what, {int min = 0, int? max}) {
  final regExp = RegExp('^(?:$pattern)\$');
  return (operands) {
    if (operands.length < min) {
      throw StrictCommandException('Name $what');
    }
    for (final (index, word) in operands.indexed) {
      if (!regExp.hasMatch(word) || (max != null && index >= max)) {
        throw StrictCommandException(
            'The word "$word" is not allowed. Allowed: $what');
      }
    }
  };
}

/// From [min] to [max] absolute paths. The program shows names and
/// properties of the files, not their content.
OperandCheck _paths({int min = 0, int? max}) => (operands) {
      if (operands.length < min) {
        throw const StrictCommandException('Name an absolute path');
      }
      if (max != null && operands.length > max) {
        throw StrictCommandException('Too many paths, at most $max allowed');
      }
      operands.forEach(checkAbsolutePath);
    };

/// Throws unless [path] is absolute, without `..` and without wildcards.
void checkAbsolutePath(String path) {
  if (!path.startsWith('/')) {
    throw StrictCommandException('"$path" is not an absolute path');
  }
  if (path.split('/').contains('..')) {
    throw StrictCommandException('".." is not allowed in the path "$path"');
  }
  if (path.contains(RegExp(r'[*?\[]'))) {
    throw StrictCommandException(
        'Wildcards are not allowed in the path "$path"; list the folder '
        'with ls');
  }
}

/// The operands of `cat` and `tail`. Whether a path is below an allowed
/// folder is checked where the command is built, together with the check on
/// the node.
void _readableFiles(List<String> operands) =>
    operands.forEach(checkAbsolutePath);

/// Nothing (one report), or `<delay> <count>`. With a delay only, vmstat and
/// iostat do not end.
void _rounds(List<String> operands) {
  if (operands.isEmpty) return;
  if (operands.length != 2 ||
      !RegExp(r'^[1-5]$').hasMatch(operands[0]) ||
      !RegExp(r'^(?:[1-9]|10)$').hasMatch(operands[1])) {
    throw const StrictCommandException(
        'Write no numbers for one report, or "<delay> <count>" with a delay '
        'of 1 to 5 seconds and a count of 1 to 10');
  }
}

void _oneHost(List<String> operands) {
  if (operands.length != 1) {
    throw const StrictCommandException('Name one host');
  }
  try {
    checkHost(operands.single, 'host');
  } on UnsafeValueException catch (e) {
    throw StrictCommandException('$e');
  }
}

/// The objects of `ip` that a caller may show. The full names and the usual
/// short ones: ip completes any abbreviation (`ip link s` is `set`).
const _ipObjects = {
  'address', 'addr', 'a', //
  'link', 'l',
  'route', 'r',
  'neighbour', 'neighbor', 'neigh', 'n',
  'rule',
};

/// The filters of `ip <object> show`, and what the value of each may be.
const _ipFilters = {
  'table': r'all|main|local|default|\d{1,10}',
  'scope': 'global|link|host|site',
  'proto': r'kernel|static|boot|dhcp|ra|bird|bgp|\d{1,3}',
  'nud': 'all|reachable|stale|failed|incomplete|delay|probe|permanent|noarp',
  'type': 'bond|bridge|dummy|ipvlan|macvlan|tun|veth|vlan|vrf|vxlan|wireguard',
  'to': _ipPrefix,
  'via': _ipPrefix,
  'src': _ipPrefix,
};
const _ipPrefix = r'[0-9A-Fa-f]*[.:][0-9A-Fa-f.:]*(?:/\d{1,3})?';

/// The words after which a device is named.
const _ipDeviceWords = {'dev', 'master', 'vrf', 'iif', 'oif'};

/// Checks the operands of `ip` and returns the network devices they name.
///
/// Those must exist: for a name that does not, the kernel runs `modprobe`
/// with that name, so `ip link show dev <module>` would load any module.
List<String> _ipDevices(List<String> operands) {
  final object = operands.firstOrNull;
  if (!_ipObjects.contains(object)) {
    throw StrictCommandException('${object == null ? 'Name what to show' : ''
            'The word "$object" is not allowed'}. Allowed: ip addr, link, '
        'route, neigh or rule, each with show or list');
  }
  if (operands.length == 1) return const []; // shows the object
  if (operands[1] != 'show' && operands[1] != 'list') {
    throw StrictCommandException('"ip $object ${operands[1]}" is not allowed, '
        'only "ip $object show" and "ip $object list"');
  }

  final showsDevices = object!.startsWith('a') || object.startsWith('l');
  final devices = <String>[];
  final words = operands.sublist(2).iterator;
  while (words.moveNext()) {
    final word = words.current;
    final filter = _ipFilters[word];
    if (filter != null || _ipDeviceWords.contains(word)) {
      if (!words.moveNext()) {
        throw StrictCommandException('The word "$word" needs a value');
      }
      final value = words.current;
      if (filter == null) {
        devices.add(_deviceName(value));
      } else if (!RegExp('^(?:$filter)\$').hasMatch(value)) {
        throw StrictCommandException(
            'The value "$value" of "$word" is not allowed');
      }
    } else if (showsDevices) {
      if (word != 'up') devices.add(_deviceName(word)); // ip addr show eth0
    } else if (word != 'default' && !RegExp('^$_ipPrefix\$').hasMatch(word)) {
      throw StrictCommandException('The word "$word" is not allowed. Allowed: '
          'an address, default, ${_ipDeviceWords.join(', ')}, '
          '${_ipFilters.keys.join(', ')}');
    }
  }
  return devices;
}

String _deviceName(String name) {
  if (!RegExp(r'^[A-Za-z0-9_][A-Za-z0-9._-]{0,14}$').hasMatch(name)) {
    throw StrictCommandException('"$name" is not the name of a network device');
  }
  return name;
}

/// One word of a filter of ss. Not `dev`, `link:` or `%<device>`: the kernel
/// would load a module with the name of a device that does not exist (see
/// [_ipDevices]). Addresses only, no host names.
const _ssFilterWord = 'state|exclude|all|connected|synchronized|bucket|big|'
    'established|syn-sent|syn-recv|fin-wait-1|fin-wait-2|time-wait|closed|'
    'unconnected|'
    'close-wait|last-ack|listening|closing|and|or|not|src|dst|sport|dport|'
    r'==?|!=|eq|ne|ge|le|gt|lt|:\d{1,5}|:[a-z][a-z0-9-]*|'
    r'::[0-9A-Fa-f:.]*(?:/\d{1,3})?|'
    r'[0-9*\[][0-9A-Fa-f:.*\]]*(?:/\d{1,3})?(?::\d{1,5})?';
