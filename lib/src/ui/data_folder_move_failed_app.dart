import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:reaprime/src/ui/startup_failure_shell.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

class DataFolderMoveFailedApp extends StatelessWidget {
  const DataFolderMoveFailedApp({super.key, required this.from});

  final String from;

  @override
  Widget build(BuildContext context) {
    return StartupFailureShell(child: DataFolderMoveFailedScreen(from: from));
  }
}

class DataFolderMoveFailedScreen extends StatelessWidget {
  const DataFolderMoveFailedScreen({super.key, required this.from});

  final String from;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 16,
                  children: [
                    ShadAlert.destructive(
                      icon: const Icon(LucideIcons.triangleAlert, size: 16),
                      title: const Text('Close Decide first'),
                      description: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: 12,
                        children: [
                          const Text(
                            'Decaid Lab could not move your data from the old '
                            'Decide folder. Your data is safe and nothing was '
                            'changed.',
                          ),
                          const Text(
                            'Close Decide, then start Decaid Lab again.',
                          ),
                          SelectableText(from),
                        ],
                      ),
                    ),
                    ShadButton.outline(
                      onPressed: () => SystemNavigator.pop(),
                      child: const Text('Close this app'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
