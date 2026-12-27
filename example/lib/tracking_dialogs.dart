import 'package:material_ui/material_ui.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';

import 'messages.dart';

/// Asks before something that cannot be taken back; true when the user
/// agrees. [destructive] draws the button in red.
Future<bool> confirmAction(
  BuildContext context, {
  required IconData icon,
  required String title,
  required String message,
  required String action,
  String cancel = 'Cancel',
  bool destructive = false,
}) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) {
      final colors = Theme.of(context).colorScheme;
      return AlertDialog(
        scrollable: true,
        icon: Icon(icon),
        title: Text(title),
        content: Text(message),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(cancel),
          ),
          FilledButton(
            style: destructive
                ? FilledButton.styleFrom(
                    backgroundColor: colors.error,
                    foregroundColor: colors.onError,
                  )
                : null,
            onPressed: () => Navigator.pop(context, true),
            child: Text(action),
          ),
        ],
      );
    },
  );
  return confirmed ?? false;
}

/// What the user picked in the setup check.
enum SetupCheckAction { setUp, batterySettings }

/// The setup check's result: every check with what to do about it.
class SetupCheckDialog extends StatelessWidget {
  const SetupCheckDialog({super.key, required this.report});

  final TrackingDoctorReport report;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final findings = report.findings.where((finding) => finding.applicable);
    final failed = findings.where((finding) => !finding.passed);
    final battery = failed.any((f) => f.code == 'battery_optimization');
    final permission = failed.any(
      (f) =>
          f.severity == TrackingDoctorFindingSeverity.error &&
          const <String>{
            'location_services',
            'always_location_permission',
            'precise_location',
            'notification_permission',
            'background_restricted',
          }.contains(f.code),
    );
    return AlertDialog(
      scrollable: true,
      title: Text(failed.isEmpty ? 'Ready to record' : 'Setup check'),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          for (final finding in findings)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Icon(
                    finding.passed
                        ? Icons.check_circle_outline
                        : Icons.warning_amber_rounded,
                    color: finding.passed ? colors.primary : colors.error,
                    semanticLabel: finding.passed ? 'OK' : 'Not OK',
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(describeFinding(finding).title),
                        if (describeFinding(finding).advice case final advice?)
                          Text(
                            advice,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Close'),
        ),
        if (permission)
          FilledButton(
            onPressed: () => Navigator.pop(context, SetupCheckAction.setUp),
            child: const Text('Set up'),
          )
        else if (battery)
          TextButton(
            onPressed: () =>
                Navigator.pop(context, SetupCheckAction.batterySettings),
            child: const Text('Battery settings'),
          ),
      ],
    );
  }
}

class RouteIdentifierDialog extends StatefulWidget {
  const RouteIdentifierDialog({super.key});

  @override
  State<RouteIdentifierDialog> createState() => _RouteIdentifierDialogState();
}

class _RouteIdentifierDialogState extends State<RouteIdentifierDialog> {
  final TextEditingController _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Name this route'),
    content: TextField(
      controller: _controller,
      autofocus: true,
      decoration: const InputDecoration(
        hintText: 'Morning delivery route',
        helperText: 'A date and time is added, so names never clash.',
        helperMaxLines: 3,
      ),
      onChanged: (_) => setState(() {}),
      onSubmitted: (_) => _submit(),
    ),
    actions: <Widget>[
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: _controller.text.trim().isEmpty ? null : _submit,
        child: const Text('Start'),
      ),
    ],
  );

  void _submit() {
    final value = _controller.text.trim();
    if (value.isNotEmpty) Navigator.pop(context, value);
  }
}

class ExportNameDialog extends StatefulWidget {
  const ExportNameDialog({
    super.key,
    required this.format,
    required this.initialFileName,
  });

  final TrackExportFormat format;
  final String initialFileName;

  @override
  State<ExportNameDialog> createState() => _ExportNameDialogState();
}

class _ExportNameDialogState extends State<ExportNameDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialFileName,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(switch (widget.format) {
      TrackExportFormat.geoJson => 'Export GeoJSON',
      TrackExportFormat.kml => 'Export KML',
      TrackExportFormat.gpx => 'Export GPX',
    }),
    content: TextField(
      controller: _controller,
      autofocus: true,
      decoration: const InputDecoration(
        labelText: 'File name',
        helperText: 'Characters a file name cannot have are replaced.',
        helperMaxLines: 3,
      ),
      onChanged: (_) => setState(() {}),
      onSubmitted: (_) => _submit(),
    ),
    actions: <Widget>[
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: _controller.text.trim().isEmpty ? null : _submit,
        child: const Text('Export'),
      ),
    ],
  );

  void _submit() {
    final value = _controller.text.trim();
    if (value.isNotEmpty) Navigator.pop(context, value);
  }
}
