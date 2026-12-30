import 'package:reaprime/src/models/data/profile.dart';

abstract interface class ProfileSupportCheck {
  /// Throws a `ProfileModeUnsupportedException` for a profile that this
  /// machine can never take. Writes nothing.
  void assertProfileSupported(Profile profile);
}

void assertProfileSupportedBy(Object? machine, Profile profile) {
  if (machine is ProfileSupportCheck) machine.assertProfileSupported(profile);
}
