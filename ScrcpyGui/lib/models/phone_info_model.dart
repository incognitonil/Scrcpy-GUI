typedef DisplaySize = ({int width, int height});

class PhoneInfoModel {
  final String deviceId;
  String? deviceName;
  List<String> packages; // package names
  Map<String, String> packageLabels; // package name -> display label
  List<String> audioCodecs; // audio codecs / encoders
  List<String> videoCodecs; // video codecs / encoders
  DisplaySize? displaySize;

  PhoneInfoModel({
    required this.deviceId,
    this.deviceName,
    this.packages = const [],
    this.packageLabels = const {},
    this.audioCodecs = const [],
    this.videoCodecs = const [],
    this.displaySize,
  });

  @override
  String toString() {
    return 'PhoneInfo(deviceId: $deviceId, deviceName: $deviceName, '
        'packages: ${packages.length}, '
        'audioCodecs: ${audioCodecs.length}, videoCodecs: ${videoCodecs.length}, '
        'displaySize: $displaySize)';
  }
}
