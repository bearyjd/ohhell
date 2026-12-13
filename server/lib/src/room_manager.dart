import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:ohhell_protocol/ohhell_protocol.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'client_conn.dart';
import 'room.dart';

/// Manages game rooms and routes new WebSocket connections.
///
/// Disconnected players are held in a grace period before being
/// permanently removed, allowing them to reconnect seamlessly.
class RoomManager {
  RoomManager({
    this.gracePeriod = const Duration(seconds: 30),
    this.reapInterval = const Duration(seconds: 60),
    this.staleRoomAge = const Duration(minutes: 5),
  });

  final Duration gracePeriod;

  /// How often [startReaper] sweeps for idle rooms.
  final Duration reapInterval;

  /// How long a room may sit with zero connections and zero pending
  /// disconnected players before the reaper force-removes it.
  final Duration staleRoomAge;

  final Map<String, Room> _rooms = {};
  final Map<String, _DisconnectedPlayer> _disconnectedPlayers = {};
  final Map<String, DateTime> _emptySince = {};
  final Random _random = Random.secure();
  int _nextPlayerId = 1;
  Timer? _reaperTimer;

  /// All active rooms (read-only access for tests).
  Map<String, Room> get rooms => Map.unmodifiable(_rooms);

  /// Starts the periodic idle-room reaper, a defense-in-depth sweep that
  /// force-removes any room sitting with zero connections and zero
  /// pending reconnects for longer than [staleRoomAge] — independent of
  /// the normal grace-period removal path in [_expireGracePeriod]. No-op
  /// if already started. Call [dispose] to stop it.
  void startReaper() {
    _reaperTimer ??= Timer.periodic(reapInterval, (_) => _reapIdleRooms());
  }

  /// Stops the periodic reaper started by [startReaper], if running.
  /// Safe to call multiple times.
  void dispose() {
    _reaperTimer?.cancel();
    _reaperTimer = null;
  }

  void _reapIdleRooms() {
    final now = DateTime.now();
    final staleCodes = <String>[];
    for (final entry in _rooms.entries) {
      final code = entry.key;
      final isIdle = entry.value.connections.isEmpty &&
          !_disconnectedPlayers.values.any((d) => d.roomCode == code);
      if (!isIdle) {
        _emptySince.remove(code);
        continue;
      }
      final since = _emptySince.putIfAbsent(code, () => now);
      if (now.difference(since) >= staleRoomAge) {
        staleCodes.add(code);
      }
    }
    for (final code in staleCodes) {
      _rooms.remove(code);
      _emptySince.remove(code);
    }
  }

  /// Handles a new WebSocket connection.
  ///
  /// Listens on the stream once. The first message must be either
  /// `join_room` or `reconnect_player`; subsequent messages are
  /// routed to the room.
  void handleNewConnection(WebSocketChannel ws) {
    String? playerId;
    Room? room;

    ws.stream.cast<String>().listen(
      (raw) {
        try {
          final json = jsonDecode(raw) as Map<String, dynamic>;
          final msg = ClientMessage.fromJson(json);

          if (playerId == null) {
            if (msg is JoinRoomMessage) {
              final result = _handleJoinRoom(ws, msg);
              if (result == null) return;
              playerId = result.playerId;
              room = result.room;
            } else if (msg is ReconnectPlayerMessage) {
              final result = _handleReconnect(ws, msg);
              if (result == null) return;
              playerId = result.playerId;
              room = result.room;
            } else {
              ws.sink.add(jsonEncode(
                const ErrorMessage(
                  message:
                      'First message must be join_room or reconnect_player',
                ).toJson(),
              ));
            }
          } else {
            room?.handleMessage(playerId!, msg);
          }
        } on Exception catch (e) {
          ws.sink.add(jsonEncode(
            ErrorMessage(message: 'Invalid message: $e').toJson(),
          ));
        }
      },
      onDone: () => _onDisconnect(playerId, room),
      onError: (Object _) => _onDisconnect(playerId, room),
    );
  }

  void _onDisconnect(String? playerId, Room? room) {
    if (playerId == null || room == null) return;
    final conn = room.connections.remove(playerId);
    if (conn == null) return;

    _disconnectedPlayers[playerId] = _DisconnectedPlayer(
      playerId: playerId,
      playerName: conn.playerName,
      roomCode: room.code,
      secret: conn.secret,
    );

    Timer(gracePeriod, () => _expireGracePeriod(playerId, room.code));
  }

  void _expireGracePeriod(String playerId, String roomCode) {
    final removed = _disconnectedPlayers.remove(playerId);
    if (removed == null) return; // already reconnected

    final room = _rooms[roomCode];
    if (room == null) return;

    room.broadcast(PlayerLeftMessage(playerId: playerId));

    final hasActive = room.connections.isNotEmpty;
    final hasDisconnected =
        _disconnectedPlayers.values.any((d) => d.roomCode == roomCode);
    if (!hasActive && !hasDisconnected) {
      _rooms.remove(roomCode);
    }
  }

  _JoinResult? _handleJoinRoom(WebSocketChannel ws, JoinRoomMessage msg) {
    final id = 'player_${_nextPlayerId++}';
    final conn = ClientConnection(
      id: id,
      channel: ws,
      playerName: msg.playerName,
      secret: _generateSecret(),
    );

    final Room room;
    final bool isHost;

    if (msg.roomCode == null) {
      final code = _generateCode();
      room = Room(code: code, hostId: id);
      _rooms[code] = room;
      isHost = true;
    } else {
      final existing = _rooms[msg.roomCode];
      if (existing == null) {
        conn.send(ErrorMessage(message: 'Room ${msg.roomCode} not found'));
        ws.sink.close();
        return null;
      }
      room = existing;
      isHost = false;
    }

    conn.roomCode = room.code;
    room.connections[id] = conn;

    conn.send(RoomJoinedMessage(
      roomCode: room.code,
      playerId: id,
      isHost: isHost,
      secret: conn.secret,
    ));
    room.broadcast(
      PlayerJoinedMessage(playerId: id, playerName: msg.playerName),
      except: id,
    );

    return _JoinResult(playerId: id, room: room);
  }

  _JoinResult? _handleReconnect(
    WebSocketChannel ws,
    ReconnectPlayerMessage msg,
  ) {
    final pending = _disconnectedPlayers[msg.playerId];
    // A wrong secret must not consume the seat, or an attacker could
    // evict the real player by guessing ids.
    if (pending != null && !_secretMatches(pending.secret, msg.secret)) {
      ws.sink.add(jsonEncode(
        const ErrorMessage(
          message: 'Reconnect failed: session expired',
        ).toJson(),
      ));
      ws.sink.close();
      return null;
    }
    final disconnected = _disconnectedPlayers.remove(msg.playerId);
    if (disconnected == null) {
      ws.sink.add(jsonEncode(
        const ErrorMessage(
          message: 'Reconnect failed: session expired',
        ).toJson(),
      ));
      ws.sink.close();
      return null;
    }

    final room = _rooms[msg.roomCode];
    if (room == null) {
      ws.sink.add(jsonEncode(
        const ErrorMessage(message: 'Room no longer exists').toJson(),
      ));
      ws.sink.close();
      return null;
    }

    final conn = ClientConnection(
      id: disconnected.playerId,
      channel: ws,
      playerName: disconnected.playerName,
      secret: disconnected.secret,
    );
    conn.roomCode = disconnected.roomCode;
    room.connections[disconnected.playerId] = conn;

    conn.send(PlayerReconnectedMessage(playerId: disconnected.playerId));
    room.broadcastGameState();

    return _JoinResult(playerId: disconnected.playerId, room: room);
  }

  /// 128-bit random per-seat secret, hex encoded.
  String _generateSecret() => List.generate(
        16,
        (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();

  /// Constant-time comparison; empty secrets never match.
  bool _secretMatches(String expected, String provided) {
    if (expected.isEmpty || expected.length != provided.length) return false;
    var diff = 0;
    for (var i = 0; i < expected.length; i++) {
      diff |= expected.codeUnitAt(i) ^ provided.codeUnitAt(i);
    }
    return diff == 0;
  }

  String _generateCode() {
    const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
    return String.fromCharCodes(
      List.generate(6, (_) => chars.codeUnitAt(_random.nextInt(chars.length))),
    );
  }
}

class _JoinResult {
  const _JoinResult({required this.playerId, required this.room});
  final String playerId;
  final Room room;
}

class _DisconnectedPlayer {
  const _DisconnectedPlayer({
    required this.playerId,
    required this.playerName,
    required this.roomCode,
    required this.secret,
  });
  final String playerId;
  final String playerName;
  final String roomCode;
  final String secret;
}
