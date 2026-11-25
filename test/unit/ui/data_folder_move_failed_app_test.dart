import 'package:flutter_test/flutter_test.dart';
import 'package:reaprime/src/ui/data_folder_move_failed_app.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

void main() {
  testWidgets('says to close Decide and start Decaid Lab again', (
    tester,
  ) async {
    await tester.pumpWidget(
      const DataFolderMoveFailedApp(
        from: r'C:\Users\u\AppData\net.tadel\Decide',
      ),
    );

    expect(find.byType(ShadApp), findsOneWidget);
    expect(find.text('Close Decide first'), findsOneWidget);
    expect(
      find.text(
        'Decaid Lab could not move your data from the old Decide folder. '
        'Your data is safe.',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('nothing was changed'), findsNothing);
    expect(
      find.text('Close Decide, then start Decaid Lab again.'),
      findsOneWidget,
    );
    expect(find.text(r'C:\Users\u\AppData\net.tadel\Decide'), findsOneWidget);
    expect(find.text('Close this app'), findsOneWidget);
  });
}
