part of 'sync_service.dart';

extension on SyncService {
  // Giữ cả mỗi tài liệu lẫn mỗi batch dưới giới hạn của Firestore.
  static const _chunkSize = 512 * 1024;
  static const _chunksPerBatch = 8;

  CollectionReference<Map<String, dynamic>> _receipts(String uid) =>
      _fs.collection('users').doc(uid).collection('receipt_files');

  CollectionReference<Map<String, dynamic>> _receiptChunks(String uid) =>
      _fs.collection('users').doc(uid).collection('receipt_chunks');

  Future<String?> _receiptPath(DatabaseExecutor db, String uid, String id) async {
    final rows = await db.rawQuery('''
      SELECT a.file_uri FROM attachments a JOIN transactions t ON t.id = a.transaction_id
      WHERE a.id = ? AND t.user_id = ?
    ''', [id, uid]);
    if (rows.isEmpty) return null;
    final file = rows.single['file_uri'] as String;
    return await File(file).exists() ? file : null;
  }

  Future<void> _uploadReceipt(
    Database db, String uid, String id, Map<String, Object?> metadata,
  ) async {
    _checkSession(uid);
    final ref = _receipts(uid).doc(id);
    final published = (await ref.get(const GetOptions(source: Source.server))
        .timeout(SyncService._timeout)).data();
    if (published != null && published['deleted'] != true) return;
    final source = await _receiptPath(db, uid, id);
    if (source == null) throw const SyncException('Thiếu tệp ảnh hóa đơn trên máy.');
    final file = await File(source).open();
    final chunks = _receiptChunks(uid);
    var index = 0;
    var finished = false;
    try {
      while (!finished) {
        _checkSession(uid);
        final batch = _fs.batch();
        var written = 0;
        while (written < _chunksPerBatch) {
          final bytes = await file.read(_chunkSize);
          if (bytes.isEmpty) {
            finished = true;
            break;
          }
          batch.set(chunks.doc('${id}_$index'), {'bytes': Blob(bytes)});
          index++;
          written++;
        }
        if (written != 0) await batch.commit().timeout(SyncService._timeout);
      }
      _checkSession(uid);
      if (index == 0) throw const SyncException('Tệp ảnh hóa đơn trống.');
      await ref.set({...metadata, 'chunk_count': index}).timeout(SyncService._timeout);
    } finally {
      await file.close();
    }
  }

  Future<String> _restoreReceipt(
    Database db, String uid, String id, Map<String, dynamic> metadata,
  ) async {
    _checkSession(uid);
    final existing = await _receiptPath(db, uid, id);
    if (existing != null) return existing;
    if (!RegExp(r'^att_[0-9]+$').hasMatch(id)) {
      throw const SyncException('Mã ảnh hóa đơn không hợp lệ.');
    }
    final count = metadata['chunk_count'] as int;
    if (count <= 0) throw const SyncException('Bản sao ảnh hóa đơn không đầy đủ.');
    final root = await getApplicationDocumentsDirectory();
    final folder = await Directory(
      path.join(root.path, 'receipts', base64Url.encode(utf8.encode(uid))),
    ).create(recursive: true);
    final extension = metadata['mime_type'] == 'image/png' ? '.png' : '.jpg';
    final target = path.join(folder.path, '$id$extension');
    final temp = File('$target.download');
    final file = await temp.open(mode: FileMode.write);
    try {
      try {
        for (var i = 0; i < count; i++) {
          _checkSession(uid);
          final chunk = await _receiptChunks(uid).doc('${id}_$i')
              .get(const GetOptions(source: Source.server)).timeout(SyncService._timeout);
          final blob = chunk.data()?['bytes'];
          if (blob is! Blob || blob.bytes.isEmpty) {
            throw const SyncException('Bản sao ảnh hóa đơn không đầy đủ.');
          }
          await file.writeFrom(blob.bytes);
        }
      } finally {
        await file.close();
      }
      _checkSession(uid);
      return (await temp.rename(target)).path;
    } finally {
      if (await temp.exists()) await temp.delete();
    }
  }

  Future<void> _deleteCloudReceipt(String uid, String id) async {
    _checkSession(uid);
    final ref = _receipts(uid).doc(id);
    final data = (await ref.get(const GetOptions(source: Source.server))
        .timeout(SyncService._timeout)).data();
    if (data == null) return;
    if (data['deleted'] != true) {
      await ref.update({'deleted': true}).timeout(SyncService._timeout);
    }
    final count = data['chunk_count'] as int;
    for (var start = 0; start < count; start += _chunksPerBatch) {
      _checkSession(uid);
      final batch = _fs.batch();
      for (var i = start; i < count && i < start + _chunksPerBatch; i++) {
        batch.delete(_receiptChunks(uid).doc('${id}_$i'));
      }
      await batch.commit().timeout(SyncService._timeout);
    }
    _checkSession(uid);
    await ref.delete().timeout(SyncService._timeout);
  }
}
