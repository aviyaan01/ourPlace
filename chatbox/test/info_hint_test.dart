import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:chatbox/widgets/empty_state.dart';
import 'package:chatbox/widgets/info_hint.dart';

void main() {
  testWidgets('InfoHint shows its message on tap', (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: Center(child: InfoHint('Only your partner sees this.'))),
    ));
    expect(find.text('Only your partner sees this.'), findsNothing);
    await tester.tap(find.byIcon(Icons.info_outline_rounded));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Only your partner sees this.'), findsOneWidget);
  });

  testWidgets('EmptyState shows one line and an optional action', (tester) async {
    var tapped = false;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: EmptyState(
          icon: Icons.chat_bubble_outline,
          title: 'No chats yet',
          actionLabel: 'Find people',
          onAction: () => tapped = true,
        ),
      ),
    ));
    expect(find.text('No chats yet'), findsOneWidget);
    await tester.tap(find.text('Find people'));
    expect(tapped, isTrue);
  });
}
