// Help for a person who typed something the command line does not know:
// the nearest switch or value they probably meant.

import '../util/edit_distance.dart';

/// The word of [known] nearest to [typed] (case ignored), when it is close
/// enough to be what was meant: at most 2 edits, 1 for short words.
String? closestWord(String typed, Iterable<String> known) {
  final t = typed.toLowerCase();
  String? best;
  var bestD = 1 << 30;
  for (final k in known) {
    final d = editDistance(t, k.toLowerCase());
    if (d < bestD) {
      bestD = d;
      best = k;
    }
  }
  final limit = t.length <= 4 ? 1 : 2;
  return bestD <= limit ? best : null;
}

/// The message for the switch [arg] that a command does not know: the
/// nearest of [known] (spelled as they are typed, `-json`, `-mindex=`)
/// and where the help is.
String unknownOptionMessage(String arg, Iterable<String> known, String help) {
  final eq = arg.indexOf('=');
  final name = eq < 0 ? arg : arg.substring(0, eq + 1);
  final near = closestWord(name, known);
  return 'Unknown option: $arg\n'
      '${near != null ? 'Did you mean $near${eq >= 0 && near.endsWith('=') ? arg.substring(eq + 1) : ''} ?\n' : ''}'
      'See the switches and examples: $help\n';
}
