import 'package:material_ui/material_ui.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';

import 'messages.dart';
import 'route_totals.dart';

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

/// Says why the location is recorded, before the first question about it;
/// true when the user goes on.
///
/// Google Play wants the text in the app, with the words "when the app is
/// closed or not in use". Apple wants a single button that leads to the
/// system's question, so only Android offers a way out here.
Future<bool> explainLocation(BuildContext context) async {
  final iPhone = Theme.of(context).platform == TargetPlatform.iOS;
  final agreed = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (context) => PopScope(
      canPop: !iPhone,
      child: AlertDialog(
        scrollable: true,
        icon: const Icon(Icons.my_location_rounded),
        title: const Text('Your location'),
        content: Text(
          'This app collects your location to record your route, even when the '
          'app is closed or not in use. When asked, choose '
          '"${iPhone ? 'Always' : 'Allow all the time'}". It records only '
          'between Start and Finish, and the routes stay on this phone.',
        ),
        actions: <Widget>[
          if (!iPhone)
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Not now'),
            ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Continue'),
          ),
        ],
      ),
    ),
  );
  return agreed ?? false;
}

/// What the user finishes.
enum FinishChoice { day, trip }

/// Asks whether the open [day] ends or the whole Trip; null when neither.
/// [records] is whether the phone records right now.
Future<FinishChoice?> chooseFinish(
  BuildContext context, {
  required int day,
  required bool records,
}) => showModalBottomSheet<FinishChoice>(
  context: context,
  showDragHandle: true,
  isScrollControlled: true,
  builder: (context) {
    final theme = Theme.of(context);
    Widget choice(
      FinishChoice value,
      IconData icon,
      String title,
      String detail,
    ) => ListTile(
      leading: Icon(icon, color: theme.colorScheme.primary),
      title: Text(title),
      subtitle: Text(detail),
      onTap: () => Navigator.pop(context, value),
    );
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                'What do you want to finish?',
                style: theme.textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            choice(
              FinishChoice.day,
              Icons.bedtime_outlined,
              'Day $day',
              '${records ? 'Recording stops. ' : ''}The Trip stays open: '
                  'start day ${day + 1} when you go on.',
            ),
            choice(
              FinishChoice.trip,
              Icons.flag_rounded,
              'The whole Trip',
              '${records ? 'Recording stops and the' : 'The'} Trip is '
                  'finished. You can still continue it later from the '
                  'history.',
            ),
            Align(
              alignment: Alignment.centerRight,
              child: Padding(
                padding: const EdgeInsets.only(right: 8, top: 4),
                child: TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Not yet'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  },
);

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

/// Asks for the route's name. It is optional, so that nobody has to type
/// before recording: the field shows the name the route gets otherwise.
class RouteIdentifierDialog extends StatefulWidget {
  const RouteIdentifierDialog({super.key});

  @override
  State<RouteIdentifierDialog> createState() => _RouteIdentifierDialogState();
}

class _RouteIdentifierDialogState extends State<RouteIdentifierDialog> {
  final TextEditingController _controller = TextEditingController();
  final String _suggested = suggestedRouteName(DateTime.now());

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
      textCapitalization: TextCapitalization.sentences,
      decoration: InputDecoration(
        hintText: _suggested,
        helperText: 'Optional. A date and time is added, so names never clash.',
        helperMaxLines: 3,
      ),
      onSubmitted: (_) => _submit(),
    ),
    actions: <Widget>[
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
      FilledButton(onPressed: _submit, child: const Text('Start')),
    ],
  );

  void _submit() {
    final name = _controller.text.trim();
    Navigator.pop(context, name.isEmpty ? _suggested : name);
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
