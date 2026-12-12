import 'package:chatbox/services/inbox_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late InMemoryInboxStore store;
  final later = DateTime.now().toUtc().add(const Duration(hours: 1));

  setUp(() => store = InMemoryInboxStore());

  test('put/list/remove round trip', () async {
    final pushId = await store.put('u1', 'blob', later);
    final listed = await store.list('u1');
    expect(listed.single.pushId, pushId);
    expect(listed.single.sealed, 'blob');
    expect(listed.single.expiresAt.millisecondsSinceEpoch, later.millisecondsSinceEpoch);

    await store.remove('u1', pushId);
    expect(await store.list('u1'), isEmpty);
  });

  test('raw record has only c and x', () async {
    await store.put('u1', 'blob', later);
    expect(store.rawRecords('u1').values.single.keys.toSet(), {'c', 'x'});
  });

  test('changes emits on put', () async {
    final expectation = expectLater(store.changes('u1'), emits(anything));
    await store.put('u1', 'blob', later);
    await expectation;
  });

  test('stores are per uid', () async {
    await store.put('u1', 'blob', later);
    expect(await store.list('u2'), isEmpty);
  });

  test('records keep insertion order', () async {
    final first = await store.put('u1', 'one', later);
    final second = await store.put('u1', 'two', later);
    expect((await store.list('u1')).map((r) => r.pushId), [first, second]);
  });
}
