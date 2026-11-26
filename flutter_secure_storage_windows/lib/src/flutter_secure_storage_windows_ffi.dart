import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:win32/win32.dart';

/// An extension on `Map<String, String>` to add support for specific
/// configuration options related to backward compatibility.
@visibleForTesting
extension OptionsExtension on Map<String, String> {
  /// Checks whether the `useBackwardCompatibility` flag is enabled in the map.
  ///
  /// Returns:
  /// - `true` if the value associated with the `useBackwardCompatibility` key
  ///   is not `'false'`.
  /// - `false` otherwise.
  bool get useBackwardCompatibility =>
      this['useBackwardCompatibility'] != 'false';
}

/// Serialises async critical sections without external dependencies.
///
/// Each [run] call waits for the previous one to finish (including error cases)
/// before starting the next, preventing concurrent read-modify-write races.
class _AsyncLock {
  Future<void> _last = Future.value();

  Future<T> run<T>(Future<T> Function() fn) {
    final next = _last.then((_) => fn());
    // Swallow errors so a failed operation does not poison future callers.
    _last = next.then<void>((_) {}, onError: (_) {});
    return next;
  }
}

/// The `FlutterSecureStorageWindows` class provides a Windows-specific
/// implementation of the `FlutterSecureStoragePlatform` interface.
///
/// This implementation uses a combination of a backward-compatible storage
/// mechanism and a platform-specific storage backend.
class FlutterSecureStorageWindows extends FlutterSecureStoragePlatform {
  /// Creates an instance of `FlutterSecureStorageWindows` with default
  /// configurations for both backward compatibility and platform-specific
  /// storage.
  FlutterSecureStorageWindows()
      : this._(
          MethodChannelFlutterSecureStorage(),
          DpapiJsonFileMapStorage(),
        );

  /// Internal constructor to initialize `FlutterSecureStorageWindows` with
  /// custom implementations for backward compatibility and platform-specific
  /// storage.
  ///
  /// Parameters:
  /// - [_backwardCompatible]: The storage mechanism used for backward
  ///   compatibility.
  /// - [_storage]: The platform-specific storage backend for Windows.
  FlutterSecureStorageWindows._(
    this._backwardCompatible,
    this._storage,
  );

  /// The storage implementation used for backward compatibility.
  final FlutterSecureStoragePlatform _backwardCompatible;

  /// The platform-specific storage implementation for Windows, using DPAPI.
  final MapStorage _storage;

  final _lock = _AsyncLock();

  /// Registers this plugin.
  static void registerWith() {
    FlutterSecureStoragePlatform.instance = FlutterSecureStorageWindows();
  }

  @override
  Future<bool> containsKey({
    required String key,
    required Map<String, String> options,
  }) =>
      _lock.run(() async {
        final map = await _storage.load(options);
        if (map.containsKey(key)) {
          return true;
        }

        if (options.useBackwardCompatibility) {
          return _backwardCompatible.containsKey(key: key, options: options);
        }

        return false;
      });

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) =>
      _lock.run(() async {
        final map = await _storage.load(options);
        final initialSize = map.length;
        map.remove(key);
        if (map.length != initialSize) {
          await _storage.save(map, options);
        }

        if (options.useBackwardCompatibility) {
          await _backwardCompatible.delete(key: key, options: options);
        }
      });

  @override
  Future<void> deleteAll({required Map<String, String> options}) =>
      _lock.run(() async {
        await _storage.clear(options);

        if (options.useBackwardCompatibility) {
          await _backwardCompatible.deleteAll(options: options);
        }
      });

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) =>
      _lock.run(() async {
        final map = await _storage.load(options);

        var result = map[key];
        if (options.useBackwardCompatibility) {
          if (result == null) {
            final compatible =
                await _backwardCompatible.read(key: key, options: options);
            if (compatible != null) {
              // Write back now, so the value should be retrieved from JSON file
              // next.
              result = map[key] = compatible;
              await _storage.save(map, options);
            }
          }

          // Clear old entry.
          await _backwardCompatible.delete(key: key, options: options);
        }

        return result;
      });

  @override
  Future<Map<String, String>> readAll({
    required Map<String, String> options,
  }) =>
      _lock.run(() async {
        final map = await _storage.load(options);
        if (!options.useBackwardCompatibility) {
          // Just return a map.
          return map;
        }

        final compatible = await _backwardCompatible.readAll(options: options);

        if (compatible.isEmpty) {
          return map;
        }

        for (final entry in compatible.entries) {
          map.putIfAbsent(entry.key, () => entry.value);
        }

        // Write back now, so the value should be retrieved from JSON file next.
        await _storage.save(map, options);

        // Clear old entries.
        await _backwardCompatible.deleteAll(options: options);

        return map;
      });

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) =>
      _lock.run(() async {
        final map = await _storage.load(options);
        map[key] = value;
        await _storage.save(map, options);

        if (options.useBackwardCompatibility) {
          // Clear old entry.
          await _backwardCompatible.delete(key: key, options: options);
        }
      });
}

/// Creates a custom instance of `FlutterSecureStorageWindows` for testing.
///
/// This factory function is annotated with `@visibleForTesting` to indicate
/// its intended use in testing scenarios. It allows specifying custom
/// implementations for backward compatibility and platform-specific storage.
///
/// Parameters:
/// - [backwardCompatible]: A custom implementation of
///   `FlutterSecureStoragePlatform` for backward-compatible storage behavior.
/// - [mapStorage]: A custom implementation of `MapStorage` for Windows secure
///   storage functionality.
///
/// Returns:
/// - An instance of `FlutterSecureStorageWindows` configured with the given
///   `backwardCompatible` and `mapStorage` implementations.
@visibleForTesting
FlutterSecureStorageWindows createFlutterSecureStorageWindows(
  FlutterSecureStoragePlatform backwardCompatible,
  MapStorage mapStorage,
) =>
    FlutterSecureStorageWindows._(backwardCompatible, mapStorage);

@visibleForTesting

/// An abstract class that defines the interface for map-based storage
/// implementations.
abstract class MapStorage {
  /// Loads a map of key-value pairs from the storage medium.
  ///
  /// Parameters:
  /// - [options]: A map of options to customize the load operation.
  FutureOr<Map<String, String>> load(Map<String, String> options);

  /// Saves a map of key-value pairs to the storage medium.
  ///
  /// Parameters:
  /// - [data]: A map containing the data to save.
  /// - [options]: A map of options to customize the save operation.
  FutureOr<void> save(Map<String, String> data, Map<String, String> options);

  /// Clears all key-value pairs from the storage medium.
  ///
  /// Parameters:
  /// - [options]: A map of options to customize the clear operation.
  FutureOr<void> clear(Map<String, String> options);
}

/// The file name used to store encrypted JSON data.
///
/// This constant is exposed for testing purposes.
@visibleForTesting
const String encryptedJsonFileName = 'flutter_secure_storage.dat';

/// The suffix of the sibling file that stages a new map before publication.
///
/// The staged file is never read. A save discards a stale one left by an
/// interrupted process before staging again.
@visibleForTesting
const String stagedJsonFileSuffix = '.staged';

// Modified for Kaname (https://github.com/sh1ny/kaname): the load and save
// paths below differ from upstream 4.2.2. Load treats only a missing file as
// empty and never deletes or overwrites the committed file. Save stages the
// ciphertext in a flushed sibling and replaces the committed file with one
// rename, retried a few times while another handle briefly blocks it. Errors
// carry fixed messages so no stored value reaches a log.

/// The fixed error for a committed file that cannot be read or decoded.
final _unreadable = PlatformException(
  code: 'UnreadableStorage',
  message: 'The secure storage file cannot be read.',
);

/// The fixed error for a map that could not be published.
final _unsaved = PlatformException(
  code: 'StorageWriteFailed',
  message: 'The secure storage file could not be saved.',
);

/// How many times a save tries to publish the staged file.
const _publishAttempts = 5;

/// The pause between two publish attempts.
const _publishRetryDelay = Duration(milliseconds: 100);

/// Windows errors a short-lived handle on either file causes: a scanner, an
/// indexer or another reader that opened it without delete sharing.
const _transientPublishErrors = {
  5, // ERROR_ACCESS_DENIED
  32, // ERROR_SHARING_VIOLATION
  33, // ERROR_LOCK_VIOLATION
};

/// A `MapStorage` implementation that uses DPAPI (Data Protection API) for
/// encryption and stores data in a JSON file on disk.
///
/// This implementation is specific to Windows platforms.
@visibleForTesting
class DpapiJsonFileMapStorage extends MapStorage {
  /// Creates an instance of `DpapiJsonFileMapStorage`.
  DpapiJsonFileMapStorage()
      : _directory = null,
        _beforePublish = null,
        _afterPublish = null,
        _beforeRetry = null;

  /// Creates a storage in [directory] for tests.
  ///
  /// [beforePublish] runs after the staged file is flushed and closed, just
  /// before it replaces the committed file. [afterPublish] runs just after
  /// the replacement. [beforeRetry], when given, replaces the pause before
  /// publish attempt `attempt` (2 to 5) after a transient failure.
  /// Everything else is the code the default constructor uses.
  @visibleForTesting
  DpapiJsonFileMapStorage.forTesting({
    required String directory,
    FutureOr<void> Function()? beforePublish,
    FutureOr<void> Function()? afterPublish,
    FutureOr<void> Function(int attempt)? beforeRetry,
  })  : _directory = directory,
        _beforePublish = beforePublish,
        _afterPublish = afterPublish,
        _beforeRetry = beforeRetry;

  final String? _directory;
  final FutureOr<void> Function()? _beforePublish;
  final FutureOr<void> Function()? _afterPublish;
  final FutureOr<void> Function(int attempt)? _beforeRetry;

  /// Retrieves the canonical path to the encrypted JSON file used for storage.
  ///
  /// This method constructs the file path based on the application's support
  /// directory.
  ///
  /// Returns:
  /// - A [FutureOr] resolving to the canonical file path as a string.
  FutureOr<String> _getJsonFilePath() async {
    final directory =
        _directory ?? (await getApplicationSupportDirectory()).path;

    return path.canonicalize(
      path.join(
        directory,
        encryptedJsonFileName,
      ),
    );
  }

  @override
  FutureOr<Map<String, String>> load(Map<String, String> options) async {
    final file = File(await _getJsonFilePath());

    final Uint8List encryptedText;
    try {
      encryptedText = await file.readAsBytes();
    } on PathNotFoundException {
      return {};
    } on FileSystemException {
      throw _unreadable;
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(_unprotect(encryptedText)));
    } on Object {
      // The error can quote decrypted text, so report only the fixed error.
      throw _unreadable;
    }

    if (decoded is! Map) {
      throw _unreadable;
    }

    final map = <String, String>{};
    for (final MapEntry(:key, :value) in decoded.entries) {
      if (key is! String || value is! String) {
        throw _unreadable;
      }
      map[key] = value;
    }
    return map;
  }

  @override
  FutureOr<void> save(
    Map<String, String> data,
    Map<String, String> options,
  ) async {
    final committedPath = await _getJsonFilePath();
    final staged = File('$committedPath$stagedJsonFileSuffix');
    try {
      final encryptedText = _protect(utf8.encode(jsonEncode(data)));
      await staged.parent.create(recursive: true);
      if (staged.existsSync()) {
        await staged.delete();
      }
      await staged.writeAsBytes(encryptedText, flush: true);
      await _beforePublish?.call();
      await _publish(staged, committedPath);
    } on Object {
      try {
        if (staged.existsSync()) {
          await staged.delete();
        }
      } on Object {
        // A later save discards the staged file.
      }
      throw _unsaved;
    }
    await _afterPublish?.call();
  }

  /// Renames [staged] over [committedPath], retrying a transient failure a
  /// bounded number of times. The last failure propagates.
  Future<void> _publish(File staged, String committedPath) async {
    for (var attempt = 1;; attempt++) {
      try {
        await staged.rename(committedPath);
        return;
      } on FileSystemException catch (e) {
        final transient =
            _transientPublishErrors.contains(e.osError?.errorCode);
        if (!transient || attempt == _publishAttempts) {
          rethrow;
        }
      }
      final beforeRetry = _beforeRetry;
      if (beforeRetry != null) {
        await beforeRetry(attempt + 1);
      } else {
        await Future<void>.delayed(_publishRetryDelay);
      }
    }
  }

  @override
  FutureOr<void> clear(Map<String, String> options) async {
    final file = File(await _getJsonFilePath());
    if (file.existsSync()) {
      try {
        await file.delete();
      } on FileSystemException catch (e) {
        // Another process has been deleted a file or parent directory
        // since previous File.exists() call.
        // We can ignore it.
        debugPrint(
          'Deleting file has been deleted by another process. $e',
        );
      }
    }
  }
}

/// Decrypts [encryptedText] with DPAPI and returns a copy of the plain text.
Uint8List _unprotect(Uint8List encryptedText) => using((alloc) {
      final pEncryptedText = alloc<Uint8>(encryptedText.length);
      pEncryptedText.asTypedList(encryptedText.length).setAll(0, encryptedText);

      // Specify size of the struct explicitly.
      final encryptedTextBlob =
          alloc.allocate<CRYPT_INTEGER_BLOB>(sizeOf<CRYPT_INTEGER_BLOB>());
      encryptedTextBlob.ref.cbData = encryptedText.length;
      encryptedTextBlob.ref.pbData = pEncryptedText;

      // Specify size of the struct explicitly.
      final plainTextBlob =
          alloc.allocate<CRYPT_INTEGER_BLOB>(sizeOf<CRYPT_INTEGER_BLOB>());
      final Win32Result(value: isUnprotected, error: unprotectError) =
          CryptUnprotectData(
        encryptedTextBlob,
        null,
        null,
        null,
        0,
        plainTextBlob,
      );
      if (!isUnprotected) {
        throw WindowsException(
          unprotectError.toHRESULT(),
          message: 'Failure on CryptUnprotectData()',
        );
      }
      return _takeBlob(plainTextBlob.ref, 'load');
    });

/// Encrypts [plainText] with DPAPI and returns a copy of the cipher text.
Uint8List _protect(Uint8List plainText) => using((alloc) {
      final pPlainText = alloc<Uint8>(plainText.length);
      pPlainText.asTypedList(plainText.length).setAll(0, plainText);

      // Specify size of the struct explicitly.
      final plainTextBlob =
          alloc.allocate<CRYPT_INTEGER_BLOB>(sizeOf<CRYPT_INTEGER_BLOB>());
      plainTextBlob.ref.cbData = plainText.length;
      plainTextBlob.ref.pbData = pPlainText;

      // Specify size of the struct explicitly.
      final encryptedTextBlob =
          alloc.allocate<CRYPT_INTEGER_BLOB>(sizeOf<CRYPT_INTEGER_BLOB>());
      final Win32Result(value: isProtected, error: protectError) =
          CryptProtectData(
        plainTextBlob,
        null,
        null,
        null,
        0,
        encryptedTextBlob,
      );
      if (!isProtected) {
        throw WindowsException(
          protectError.toHRESULT(),
          message: 'Failure on CryptProtectData()',
        );
      }
      return _takeBlob(encryptedTextBlob.ref, 'save');
    });

/// Copies the bytes of a DPAPI output [blob] and frees its buffer.
Uint8List _takeBlob(CRYPT_INTEGER_BLOB blob, String operation) {
  if (blob.pbData.address == NULL) {
    throw WindowsException(
      ERROR_OUTOFMEMORY.toHRESULT(),
      message: 'Failure on DPAPI',
    );
  }
  try {
    return Uint8List.fromList(blob.pbData.asTypedList(blob.cbData));
  } finally {
    final Win32Result(value: localFreeResult, error: localFreeError) =
        LocalFree(HLOCAL(blob.pbData.cast()));
    if (!localFreeResult.isNull) {
      debugPrint(
        '$operation: Failed to LocalFree with: '
        '${localFreeError.toHRESULT().toHexString()}',
      );
    }
  }
}
