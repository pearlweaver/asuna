/// Paths exposed by the daemon's HTTP API.
///
/// Constants only: the client (`ApiClient`) owns transport, this class owns
/// the surface so repositories and controllers never spell a path twice.
abstract final class Api {
  static const String health = '/api/health';
  static const String gate = '/api/gate';
  static const String text = '/api/text';
  static const String voice = '/api/voice';
  static const String question = '/api/question';
  static const String permission = '/api/permission';
  static const String interrupt = '/api/interrupt';
  static const String elevate = '/api/elevate';
  static const String historyDays = '/api/history/days';
  static const String historyDay = '/api/history/day';
  static const String reminders = '/api/reminders';
  static const String driveList = '/api/drive/list';
  static const String driveDownload = '/api/drive/download';
  static const String driveView = '/api/drive/view';
  static const String quickAction = '/api/quick-action';
  static const String scopedCommands = '/api/scoped-commands';
  static const String scopedCommand = '/api/scoped-command';
  static const String restartService = '/api/internal/restart';
  static const String sessionCheck = '/api/session/check';
  static const String settings = '/api/settings';
  static const String reactions = '/api/reactions';

  /// A drive operation path, for operations without a named constant.
  static String drive(String op) => '/api/drive/$op';
}
