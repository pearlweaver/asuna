/// A shell command the daemon exposes under /api/scoped-commands.
class ScopedCommand {
  const ScopedCommand({required this.name, required this.label});

  factory ScopedCommand.fromJson(Map<String, dynamic> json) => ScopedCommand(
        name: (json['name'] as String?) ?? '',
        label: (json['label'] as String?) ?? '',
      );

  final String name;
  final String label;
}

/// The result of running a scoped command.
class ActionResult {
  const ActionResult({required this.ok, this.output, this.error});

  factory ActionResult.fromJson(Map<String, dynamic> json) => ActionResult(
        ok: json['ok'] == true,
        output: json['output'] as String?,
        error: json['error'] as String?,
      );

  final bool ok;
  final String? output;
  final String? error;
}
