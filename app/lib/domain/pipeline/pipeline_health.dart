/// Health of the running studio pipeline, surfaced to the UI.
///
/// Capturing engines and workers already fail with exceptions; those were
/// previously only printed to the console. Every stage now reports here so
/// the preview can explain itself instead of looking frozen.
enum PipelineHealthLevel { ok, degraded, failed }

class PipelineHealth {
  final PipelineHealthLevel level;

  /// Human-readable stage, e.g. "face tracking", "avatar engine".
  final String? stage;

  /// Short, user-facing message.
  final String? message;

  /// Full diagnostic text (stack trace, worker log tail) for "copy details".
  final String? detail;

  final DateTime timestamp;

  PipelineHealth({
    required this.level,
    this.stage,
    this.message,
    this.detail,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  factory PipelineHealth.ok() => PipelineHealth(level: PipelineHealthLevel.ok);

  factory PipelineHealth.degraded({
    required String stage,
    required String message,
    String? detail,
  }) =>
      PipelineHealth(
        level: PipelineHealthLevel.degraded,
        stage: stage,
        message: message,
        detail: detail,
      );

  factory PipelineHealth.failed({
    required String stage,
    required String message,
    String? detail,
  }) =>
      PipelineHealth(
        level: PipelineHealthLevel.failed,
        stage: stage,
        message: message,
        detail: detail,
      );

  bool get isOk => level == PipelineHealthLevel.ok;
}
