// SPDX-FileCopyrightText: 2019-Present Famedly GmbH
//
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:async/async.dart';
import 'package:collection/collection.dart';
import 'package:html_unescape/html_unescape.dart';
import 'package:mime/mime.dart';

import '../matrix.dart';
import 'models/timeline_chunk.dart';
import 'utils/cached_stream_controller.dart';
import 'utils/file_send_request_credentials.dart';
import 'utils/markdown.dart';
import 'utils/marked_unread.dart';
import 'utils/space_child.dart';

/// max PDU size for server to accept the event with some buffer incase the server adds unsigned data f.ex age
/// https://spec.matrix.org/v1.9/client-server-api/#size-limits
const int maxPDUSize = 60000;

const String messageSendingStatusKey =
    'com.famedly.famedlysdk.message_sending_status';

const String fileSendingStatusKey =
    'com.famedly.famedlysdk.file_sending_status';

/// Represents a Matrix room.
class Room {
  /// The full qualified Matrix ID for the room in the format '!localid:server.abc'.
  final String id;

  /// Membership status of the user for this room.
  Membership membership;

  /// The count of unread notifications.
  int notificationCount;

  /// The count of highlighted notifications.
  int highlightCount;

  /// A token that can be supplied to the from parameter of the rooms/{roomId}/messages endpoint.
  String? prev_batch;

  RoomSummary summary;

  /// The room states are a key value store of the key (`type`,`state_key`) => State(event).
  /// In a lot of cases the `state_key` might be an empty string. You **should** use the
  /// methods `getState()` and `setState()` to interact with the room states.
  Map<String, Map<String, StrippedStateEvent>> states = {};

  /// Key-Value store for ephemerals.
  Map<String, BasicEvent> ephemerals = {};

  /// Key-Value store for private account data only visible for this user.
  Map<String, BasicEvent> roomAccountData = {};

  /// Queue of sending events
  /// NOTE: This shouldn't be modified directly, use [sendEvent] instead. This is only used for testing.
  final sendingQueue = <Completer>[];

  /// Laufende Datei-Uploads je Transaktions-ID: `true` = Abbruch verlangt.
  /// `Event.cancelSend()` setzt das Zeichen; der Upload endet dann mit
  /// [UploadAbgebrochen] und der Platzhalter wird still entfernt (15.09.2026:
  /// vorher lief ein abgebrochener 314-MB-Upload im Hintergrund weiter und
  /// stellte die Nachricht am Ende trotzdem zu).
  final _laufendeUploads = <String, bool>{};

  /// Bricht einen laufenden Upload ab. Gibt true zurueck, wenn zu [txid]
  /// gerade ein Upload laeuft.
  bool uploadAbbrechen(String txid) {
    if (!_laufendeUploads.containsKey(txid)) return false;
    _laufendeUploads[txid] = true;
    return true;
  }

  bool _uploadAbgebrochen(String txid) => _laufendeUploads[txid] == true;

  /// Laeuft zu [txid] gerade ein Datei-Upload? `Event` markiert ein solches
  /// Ereignis nicht nach Alter als gescheitert (26.12.2026).
  bool uploadLaeuft(String? txid) => _laufendeUploads.containsKey(txid);

  /// List of transaction IDs of events that are currently queued to be sent
  final sendingQueueEventsByTxId = <String>[];

  Timer? _clearTypingIndicatorTimer;

  Map<String, dynamic> toJson() => {
    'id': id,
    'membership': membership.toString().split('.').last,
    'highlight_count': highlightCount,
    'notification_count': notificationCount,
    'prev_batch': prev_batch,
    'summary': summary.toJson(),
    'last_event': lastEvent?.toJson(),
  };

  factory Room.fromJson(Map<String, dynamic> json, Client client) {
    final room = Room(
      client: client,
      id: json['id'],
      membership: Membership.values.singleWhere(
        (m) => m.toString() == 'Membership.${json['membership']}',
        orElse: () => Membership.join,
      ),
      notificationCount: json['notification_count'],
      highlightCount: json['highlight_count'],
      prev_batch: json['prev_batch'],
      summary: RoomSummary.fromJson(Map<String, dynamic>.from(json['summary'])),
    );
    if (json['last_event'] != null) {
      room.lastEvent = Event.fromJson(json['last_event'], room);
    }
    return room;
  }

  /// Flag if the room is partial, meaning not all state events have been loaded yet
  bool partial = true;

  /// Post-loads the room.
  /// This load all the missing state events for the room from the database
  /// If the room has already been loaded, this does nothing.
  Future<void> postLoad() async {
    if (!partial) {
      return;
    }
    final allStates = await client.database
        .getUnimportantRoomEventStatesForRoom(
          client.importantStateEvents.toList(),
          this,
        );

    for (final state in allStates) {
      setState(state);
    }
    partial = false;
  }

  /// Agent-Ecosystem (03.12.2026, Sicherheitskorrektur): Entscheidet für JEDEN
  /// Datei-Upload, ob verschlüsselt wird — und sendet in einem verschlüsselten
  /// Raum nie still unverschlüsselt.
  ///
  /// Anlass: Am 03.12.2026 ging aus der Mac-App ein Bild in einen verschlüsselten
  /// Raum, dessen Ereignis Megolm-verschlüsselt war, dessen Datei und Vorschaubild
  /// aber im Klartext in der Medienablage lagen (`url` statt `file`). Die alte
  /// Entscheidung `encrypted && client.encryptionEnabled` fiel VOR dem Hochladen
  /// und ergab falsch, sobald eines von beiden in diesem Augenblick (noch) nicht
  /// galt; das spätere Senden verschlüsselte dann trotzdem.
  ///
  /// * Raumzustand noch nicht vollständig geladen: zuerst [postLoad], dann
  ///   erneut prüfen.
  /// * Raum verschlüsselt, Verschlüsselung des Clients aber nicht bereit:
  ///   [DateiVerschluesselungNichtBereit] — der Aufrufer bricht ab, statt die
  ///   Datei unverschlüsselt hochzuladen.
  /// * Raum unverschlüsselt: `false`.
  Future<bool> dateiVerschluesselungErzwingen() async {
    if (!encrypted && partial) {
      await postLoad();
    }
    if (!encrypted) return false;
    if (!client.encryptionEnabled) {
      throw DateiVerschluesselungNichtBereit(id);
    }
    return true;
  }

  /// Returns the [Event] for the given [typeKey] and optional [stateKey].
  /// If no [stateKey] is provided, it defaults to an empty string.
  /// This returns either a `StrippedStateEvent` for rooms with membership
  /// "invite" or a `User`/`Event`. If you need additional information like
  /// the Event ID or originServerTs you need to do a type check like:
  /// ```dart
  /// if (state is Event) { /*...*/ }
  /// ```
  StrippedStateEvent? getState(String typeKey, [String stateKey = '']) =>
      states[typeKey]?[stateKey];

  /// Adds the [state] to this room and overwrites a state with the same
  /// typeKey/stateKey key pair if there is one.
  void setState(StrippedStateEvent state) {
    // Ignore other non-state events
    final stateKey = state.stateKey;

    // For non invite rooms this is usually an Event and we should validate
    // the room ID:
    if (state is Event) {
      final roomId = state.roomId;
      if (roomId != id) {
        Logs().wtf('Tried to set state event for wrong room!');
        assert(roomId == id);
        return;
      }
    }

    if (stateKey == null) {
      Logs().w(
        'Tried to set a non state event with type "${state.type}" as state event for a room',
      );
      assert(stateKey != null);
      return;
    }

    (states[state.type] ??= {})[stateKey] = state;

    client.onRoomState.add((roomId: id, state: state));
  }

  /// ID of the fully read marker event.
  String get fullyRead =>
      roomAccountData['m.fully_read']?.content.tryGet<String>('event_id') ?? '';

  /// If something changes, this callback will be triggered. Will return the
  /// room id.
  @Deprecated('Use `client.onSync` instead and filter for this room ID')
  final CachedStreamController<String> onUpdate = CachedStreamController();

  /// If there is a new session key received, this will be triggered with
  /// the session ID.
  final CachedStreamController<String> onSessionKeyReceived =
      CachedStreamController();

  /// The name of the room if set by a participant.
  String get name {
    final n = getState(EventTypes.RoomName)?.content['name'];
    return (n is String) ? n : '';
  }

  /// The pinned events for this room. If there are none this returns an empty
  /// list.
  List<String> get pinnedEventIds {
    final pinned = getState(EventTypes.RoomPinnedEvents)?.content['pinned'];
    return pinned is Iterable ? pinned.map((e) => e.toString()).toList() : [];
  }

  /// Returns the heroes as `User` objects.
  /// This is very useful if you want to make sure that all users are loaded
  /// from the database, that you need to correctly calculate the displayname
  /// and the avatar of the room.
  Future<List<User>> loadHeroUsers() async {
    // For invite rooms request own user and invitor.
    if (membership == Membership.invite) {
      final ownUser = await requestUser(client.userID!, requestProfile: false);
      if (ownUser != null) await requestUser(ownUser.senderId);
    }

    var heroes = summary.mHeroes;
    if (heroes == null) {
      final directChatMatrixID = this.directChatMatrixID;
      if (directChatMatrixID != null) {
        heroes = [directChatMatrixID];
      }
    }

    if (heroes == null) return [];

    return await Future.wait(
      heroes.map(
        (hero) async =>
            (await requestUser(hero, ignoreErrors: true)) ??
            User(hero, room: this),
      ),
    );
  }

  /// Returns a localized displayname for this server. If the room is a groupchat
  /// without a name, then it will return the localized version of 'Group with Alice' instead
  /// of just 'Alice' to make it different to a direct chat.
  /// Empty chats will become the localized version of 'Empty Chat'.
  /// Please note, that necessary room members are lazy loaded. To be sure
  /// that you have the room members, call and await `Room.loadHeroUsers()`
  /// before.
  /// This method requires a localization class which implements [MatrixLocalizations]
  String getLocalizedDisplayname([
    MatrixLocalizations i18n = const MatrixDefaultLocalizations(),
  ]) {
    if (name.isNotEmpty) return name;

    final canonicalAlias = this.canonicalAlias.localpart;
    if (canonicalAlias != null && canonicalAlias.isNotEmpty) {
      return canonicalAlias;
    }

    final directChatMatrixID = this.directChatMatrixID;
    final heroes = summary.mHeroes ?? [];
    if (directChatMatrixID != null && heroes.isEmpty) {
      heroes.add(directChatMatrixID);
    }
    if (heroes.isNotEmpty) {
      final result = heroes
          .where(
            // removing oneself from the hero list
            (hero) => hero.isNotEmpty && hero != client.userID,
          )
          .map(
            (hero) => unsafeGetUserFromMemoryOrFallback(
              hero,
            ).calcDisplayname(i18n: i18n),
          )
          .join(', ');
      if (isAbandonedDMRoom) {
        return i18n.wasDirectChatDisplayName(result);
      }

      return isDirectChat ? result : i18n.groupWith(result);
    }
    if (membership == Membership.invite) {
      final ownMember = unsafeGetUserFromMemoryOrFallback(client.userID!);

      if (ownMember.senderId != ownMember.stateKey) {
        return i18n.invitedBy(
          unsafeGetUserFromMemoryOrFallback(
            ownMember.senderId,
          ).calcDisplayname(i18n: i18n),
        );
      }
    }
    if (membership == Membership.leave) {
      if (directChatMatrixID != null) {
        return i18n.wasDirectChatDisplayName(
          unsafeGetUserFromMemoryOrFallback(
            directChatMatrixID,
          ).calcDisplayname(i18n: i18n),
        );
      }
    }
    return i18n.emptyChat;
  }

  /// The topic of the room if set by a participant.
  String get topic {
    final t = getState(EventTypes.RoomTopic)?.content['topic'];
    return t is String ? t : '';
  }

  /// The avatar of the room if set by a participant.
  /// Please note, that necessary room members are lazy loaded. To be sure
  /// that you have the room members, call and await `Room.loadHeroUsers()`
  /// before.
  Uri? get avatar {
    // Check content of `m.room.avatar`
    final avatarUrl = getState(
      EventTypes.RoomAvatar,
    )?.content.tryGet<String>('url');
    if (avatarUrl != null) {
      return Uri.tryParse(avatarUrl);
    }

    // Room has no avatar and is not a direct chat
    final directChatMatrixID = this.directChatMatrixID;
    if (directChatMatrixID != null) {
      return unsafeGetUserFromMemoryOrFallback(directChatMatrixID).avatarUrl;
    }

    return null;
  }

  /// The address in the format: #roomname:homeserver.org.
  String get canonicalAlias {
    final alias = getState(EventTypes.RoomCanonicalAlias)?.content['alias'];
    return (alias is String) ? alias : '';
  }

  /// Sets the canonical alias. If the [canonicalAlias] is not yet an alias of
  /// this room, it will create one.
  Future<void> setCanonicalAlias(String canonicalAlias) async {
    final aliases = await client.getLocalAliases(id);
    if (!aliases.contains(canonicalAlias)) {
      await client.setRoomAlias(canonicalAlias, id);
    }
    await client.setRoomStateWithKey(id, EventTypes.RoomCanonicalAlias, '', {
      'alias': canonicalAlias,
    });
  }

  String? _cachedDirectChatMatrixId;

  /// If this room is a direct chat, this is the matrix ID of the user.
  /// Returns null otherwise.
  String? get directChatMatrixID {
    // Calculating the directChatMatrixId can be expensive. We cache it and
    // validate the cache instead every time.
    final cache = _cachedDirectChatMatrixId;
    if (cache != null) {
      final roomIds = client.directChats[cache];
      if (roomIds != null && roomIds.contains(id)) {
        return cache;
      }
    }

    if (membership == Membership.invite) {
      final userID = client.userID;
      if (userID == null) return null;
      final invitation = getState(EventTypes.RoomMember, userID);
      if (invitation != null && invitation.content['is_direct'] == true) {
        return _cachedDirectChatMatrixId = invitation.senderId;
      }
    }

    final mxId = client.directChats.entries
        .firstWhereOrNull((e) => e.value.contains(id))
        ?.key;
    if (mxId?.isValidMatrixIdStrict() == true) {
      return _cachedDirectChatMatrixId = mxId;
    }
    return _cachedDirectChatMatrixId = null;
  }

  /// Whether this is a direct chat or not.
  ///
  /// Returns `true` if this room is marked as a direct chat in the user's
  /// `m.direct` account data. Note that this is a user-level annotation,
  /// not an inherent property of the room - a room with only 2 members
  /// is NOT automatically considered a direct chat.
  ///
  /// To mark a room as a direct chat, use [addToDirectChat] or set
  /// `isDirect: true` when creating the room.
  bool get isDirectChat => directChatMatrixID != null;

  Event? lastEvent;

  /// Fetches the most recent event in the timeline from the server to have
  /// a valid preview after receiving a limited timeline from the sync. Will
  /// be triggered by the sync loop on demand. Multiple requests will be
  /// combined to the same request.
  Future<Event?> refreshLastEvent({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final lastEvent = _refreshingLastEvent ??= _refreshLastEvent();
    _refreshingLastEvent = null;
    return lastEvent;
  }

  Future<Event?>? _refreshingLastEvent;

  Future<Event?> _refreshLastEvent({
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (membership != Membership.join) return null;

    final filter = StateFilter(types: client.roomPreviewLastEvents.toList());
    final result = await client
        .getRoomEvents(
          id,
          Direction.b,
          limit: 1,
          filter: jsonEncode(filter.toJson()),
        )
        .timeout(timeout);
    final matrixEvent = result.chunk.firstOrNull;
    if (matrixEvent == null) {
      if (lastEvent?.type == EventTypes.refreshingLastEvent) {
        lastEvent = null;
      }
      Logs().d('No last event found for room', id);
      return null;
    }
    var event = Event.fromMatrixEvent(
      matrixEvent,
      this,
      status: EventStatus.synced,
    );
    if (event.type == EventTypes.Encrypted) {
      final encryption = client.encryption;
      if (encryption != null) {
        event = await encryption.decryptRoomEvent(event);
      }
    }
    lastEvent = event;

    Logs().d('Refreshed last event for room', id);

    // Trigger sync handling so that lastEvent gets stored and room list gets
    // updated.
    await _handleFakeSync(
      SyncUpdate(
        nextBatch: '',
        rooms: RoomsUpdate(
          join: {
            id: JoinedRoomUpdate(timeline: TimelineUpdate(limited: false)),
          },
        ),
      ),
    );

    return event;
  }

  void setEphemeral(BasicEvent ephemeral) {
    ephemerals[ephemeral.type] = ephemeral;
    if (ephemeral.type == 'm.typing') {
      _clearTypingIndicatorTimer?.cancel();
      _clearTypingIndicatorTimer = Timer(client.typingIndicatorTimeout, () {
        ephemerals.remove('m.typing');
      });
    }
  }

  /// Returns a list of all current typing users.
  List<User> get typingUsers {
    final typingMxid = ephemerals['m.typing']?.content['user_ids'];
    return (typingMxid is List)
        ? typingMxid
              .cast<String>()
              .map(unsafeGetUserFromMemoryOrFallback)
              .toList()
        : [];
  }

  /// Your current client instance.
  final Client client;

  Room({
    required this.id,
    this.membership = Membership.join,
    this.notificationCount = 0,
    this.highlightCount = 0,
    this.prev_batch,
    required this.client,
    Map<String, BasicEvent>? roomAccountData,
    RoomSummary? summary,
    this.lastEvent,
    LatestReceiptState? receiptState,
  }) : roomAccountData = roomAccountData ?? <String, BasicEvent>{},
       summary = summary ?? RoomSummary.fromJson({}),
       receiptState = receiptState ?? LatestReceiptState.empty();

  /// The default count of how much events should be requested when requesting the
  /// history of this room.
  static const int defaultHistoryCount = 30;

  /// Checks if this is an abandoned DM room where the other participant has
  /// left the room. This is false when there are still other users in the room
  /// or the room is not marked as a DM room.
  bool get isAbandonedDMRoom {
    final directChatMatrixID = this.directChatMatrixID;

    if (directChatMatrixID == null) return false;
    final dmPartnerMembership = unsafeGetUserFromMemoryOrFallback(
      directChatMatrixID,
    ).membership;
    return dmPartnerMembership == Membership.leave &&
        summary.mJoinedMemberCount == 1 &&
        summary.mInvitedMemberCount == 0;
  }

  /// Calculates the displayname. First checks if there is a name, then checks for a canonical alias and
  /// then generates a name from the heroes.
  @Deprecated('Use `getLocalizedDisplayname()` instead')
  String get displayname => getLocalizedDisplayname();

  /// When was the last event received.
  DateTime get latestEventReceivedTime {
    final lastEventTime = lastEvent?.originServerTs;
    if (lastEventTime != null) return lastEventTime;

    if (membership == Membership.invite) return DateTime.now();
    final createEvent = getState(EventTypes.RoomCreate);
    if (createEvent is MatrixEvent) return createEvent.originServerTs;

    return DateTime(0);
  }

  /// Call the Matrix API to change the name of this room. Returns the event ID of the
  /// new m.room.name event.
  Future<String> setName(String newName) => client.setRoomStateWithKey(
    id,
    EventTypes.RoomName,
    '',
    {'name': newName},
  );

  /// Call the Matrix API to change the topic of this room.
  Future<String> setDescription(String newName) => client.setRoomStateWithKey(
    id,
    EventTypes.RoomTopic,
    '',
    {'topic': newName},
  );

  /// Add a tag to the room.
  Future<void> addTag(String tag, {double? order}) =>
      client.setRoomTag(client.userID!, id, tag, Tag(order: order));

  /// Removes a tag from the room.
  Future<void> removeTag(String tag) =>
      client.deleteRoomTag(client.userID!, id, tag);

  // Tag is part of client-to-server-API, so it uses strict parsing.
  // For roomAccountData, permissive parsing is more suitable,
  // so it is implemented here.
  static Tag _tryTagFromJson(Object o) {
    if (o is Map<String, dynamic>) {
      return Tag(
        order: o.tryGet<num>('order', TryGet.silent)?.toDouble(),
        additionalProperties: Map.from(o)..remove('order'),
      );
    }
    return Tag();
  }

  /// Returns all tags for this room.
  Map<String, Tag> get tags {
    final tags = roomAccountData['m.tag']?.content['tags'];

    if (tags is Map) {
      final parsedTags = tags.map(
        (k, v) => MapEntry<String, Tag>(k, _tryTagFromJson(v)),
      );
      parsedTags.removeWhere((k, v) => !TagType.isValid(k));
      return parsedTags;
    }

    return {};
  }

  bool get markedUnread {
    return MarkedUnread.fromJson(
      roomAccountData[EventType.markedUnread]?.content ??
          roomAccountData[EventType.oldMarkedUnread]?.content ??
          {},
    ).unread;
  }

  /// Checks if the last event has a read marker of the user.
  /// Warning: This compares the origin server timestamp which might not map
  /// to the real sort order of the timeline.
  bool get hasNewMessages {
    final lastEvent = this.lastEvent;

    // There is no known event or the last event is only a state fallback event,
    // we assume there is no new messages.
    if (lastEvent == null ||
        !client.roomPreviewLastEvents.contains(lastEvent.type)) {
      return false;
    }

    // Read marker is on the last event so no new messages.
    if (lastEvent.receipts.any(
      (receipt) => receipt.user.senderId == client.userID!,
    )) {
      return false;
    }

    // If the last event is sent, we mark the room as read.
    if (lastEvent.senderId == client.userID) return false;

    // Get the timestamp of read marker and compare
    final readAtMilliseconds = receiptState.global.latestOwnReceipt?.ts ?? 0;
    return readAtMilliseconds < lastEvent.originServerTs.millisecondsSinceEpoch;
  }

  LatestReceiptState receiptState;

  /// Returns true if this room is unread. To check if there are new messages
  /// in muted rooms, use [hasNewMessages].
  bool get isUnread => notificationCount > 0 || markedUnread;

  /// Returns true if this room is to be marked as unread. This extends
  /// [isUnread] to rooms with [Membership.invite].
  bool get isUnreadOrInvited => isUnread || membership == Membership.invite;

  @Deprecated('Use waitForRoomInSync() instead')
  Future<SyncUpdate> get waitForSync => waitForRoomInSync();

  /// Wait for the room to appear in join, leave or invited section of the
  /// sync.
  Future<SyncUpdate> waitForRoomInSync() async {
    return await client.waitForRoomInSync(id);
  }

  /// Sets an unread flag manually for this room. This changes the local account
  /// data model before syncing it to make sure
  /// this works if there is no connection to the homeserver. This does **not**
  /// set a read marker!
  Future<void> markUnread(bool unread) async {
    if (unread == markedUnread) return;
    if (membership != Membership.join) {
      throw Exception(
        'Can not markUnread on a room with membership $membership',
      );
    }
    final content = MarkedUnread(unread).toJson();
    await _handleFakeSync(
      SyncUpdate(
        nextBatch: '',
        rooms: RoomsUpdate(
          join: {
            id: JoinedRoomUpdate(
              accountData: [
                BasicEvent(content: content, type: EventType.markedUnread),
              ],
            ),
          },
        ),
      ),
    );
    await client.setAccountDataPerRoom(
      client.userID!,
      id,
      EventType.markedUnread,
      content,
    );
  }

  /// Returns true if this room has a m.favourite tag.
  bool get isFavourite => tags[TagType.favourite] != null;

  /// Returns true if this room has a m.favourite tag.
  bool get isLowPriority => tags[TagType.lowPriority] != null;

  /// Sets the m.favourite tag for this room.
  Future<void> setFavourite(bool favourite) =>
      favourite ? addTag(TagType.favourite) : removeTag(TagType.favourite);

  /// Sets the m.low_priority tag for this room.
  Future<void> setLowPriority(bool lowPriority) => lowPriority
      ? addTag(TagType.lowPriority)
      : removeTag(TagType.lowPriority);

  /// Call the Matrix API to change the pinned events of this room.
  Future<String> setPinnedEvents(List<String> pinnedEventIds) =>
      client.setRoomStateWithKey(id, EventTypes.RoomPinnedEvents, '', {
        'pinned': pinnedEventIds,
      });

  /// returns the resolved mxid for a mention string, or null if none found
  String? getMention(String mention) => getParticipants()
      .firstWhereOrNull((u) => u.mentionFragments.contains(mention))
      ?.id;

  /// Sends a normal text message to this room. Returns the event ID generated
  /// by the server for this message.
  Future<String?> sendTextEvent(
    String message, {
    String? txid,
    Event? inReplyTo,
    String? editEventId,
    bool parseMarkdown = true,
    bool parseCommands = true,
    String msgtype = MessageTypes.Text,
    String? threadRootEventId,
    String? threadLastEventId,
    StringBuffer? commandStdout,
    bool addMentions = true,

    /// Displays an event in the timeline with the transaction ID as the event
    /// ID and a status of SENDING, SENT or ERROR until it gets replaced by
    /// the sync event. Using this can display a different sort order of events
    /// as the sync event does replace but not relocate the pending event.
    bool displayPendingEvent = true,
  }) {
    if (parseCommands) {
      return client.parseAndRunCommand(
        this,
        message,
        inReplyTo: inReplyTo,
        editEventId: editEventId,
        txid: txid,
        threadRootEventId: threadRootEventId,
        threadLastEventId: threadLastEventId,
        stdout: commandStdout,
      );
    }
    final event = <String, dynamic>{'msgtype': msgtype, 'body': message};

    if (addMentions) {
      var potentialMentions =
          message
              .split('@')
              .map(
                (text) => text.startsWith('[')
                    ? '@${text.split(']').first}]'
                    : '@${text.split(RegExp(r'\s+')).first}',
              )
              .toList()
            ..removeAt(0);

      final hasRoomMention = potentialMentions.remove('@room');

      potentialMentions =
          potentialMentions
              .map(
                (mention) => mention.isValidMatrixIdStrict()
                    ? mention
                    : getMention(mention),
              )
              .nonNulls
              .toSet() // Deduplicate
              .toList()
            ..remove(client.userID); // We should never mention ourself.

      // https://spec.matrix.org/v1.7/client-server-api/#mentioning-the-replied-to-user
      if (inReplyTo != null) potentialMentions.add(inReplyTo.senderId);

      if (hasRoomMention || potentialMentions.isNotEmpty) {
        event['m.mentions'] = {
          if (hasRoomMention) 'room': true,
          if (potentialMentions.isNotEmpty) 'user_ids': potentialMentions,
        };
      }
    }

    if (parseMarkdown) {
      final html = markdown(
        event['body'],
        getEmotePacks: () => getImagePacksFlat(ImagePackUsage.emoticon),
        getMention: getMention,
        convertLinebreaks: client.convertLinebreaksInFormatting,
        enableLatex: client.enableLatexMarkdown,
      );
      // if the decoded html is the same as the body, there is no need in sending a formatted message
      if (HtmlUnescape().convert(html.replaceAll(RegExp(r'<br />\n?'), '\n')) !=
          event['body']) {
        event['format'] = 'org.matrix.custom.html';
        event['formatted_body'] = html;
      }
    }
    return sendEvent(
      event,
      txid: txid,
      inReplyTo: inReplyTo,
      editEventId: editEventId,
      threadRootEventId: threadRootEventId,
      threadLastEventId: threadLastEventId,
      displayPendingEvent: displayPendingEvent,
    );
  }

  /// Sends a reaction to an event with an [eventId] and the content [key] into a room.
  /// Returns the event ID generated by the server for this reaction.
  Future<String?> sendReaction(String eventId, String key, {String? txid}) {
    return sendEvent(
      {
        'm.relates_to': {
          'rel_type': RelationshipTypes.reaction,
          'event_id': eventId,
          'key': key,
        },
      },
      type: EventTypes.Reaction,
      txid: txid,
    );
  }

  /// Sends the location with description [body] and geo URI [geoUri] into a room.
  /// Returns the event ID generated by the server for this message.
  Future<String?> sendLocation(String body, String geoUri, {String? txid}) {
    final event = <String, dynamic>{
      'msgtype': 'm.location',
      'body': body,
      'geo_uri': geoUri,
    };
    return sendEvent(event, txid: txid);
  }

  /// Sends a [file] to this room after uploading it. Returns the mxc uri of
  /// the uploaded file. If [waitUntilSent] is true, the future will wait until
  /// the message event has received the server. Otherwise the future will only
  /// wait until the file has been uploaded.
  /// Optionally specify [extraContent] to tack on to the event.
  ///
  /// In case [file] is a [MatrixImageFile] or a [MatrixVideoFile] (with
  /// [Client.customVideoThumbnailGenerator] set), [thumbnail] is automatically
  /// computed unless it is explicitly provided.
  /// Set [shrinkImageMaxDimension] to for example `1600` if you want to shrink
  /// your image before sending. This is ignored if the File is not a
  /// [MatrixImageFile].
  Future<String?> sendFileEvent(
    MatrixFile file, {
    String? txid,
    Event? inReplyTo,
    String? editEventId,
    int? shrinkImageMaxDimension,
    MatrixImageFile? thumbnail,
    Map<String, dynamic>? extraContent,
    String? threadRootEventId,
    String? threadLastEventId,

    /// Displays an event in the timeline with the transaction ID as the event
    /// ID and a status of SENDING, SENT or ERROR until it gets replaced by
    /// the sync event. Using this can display a different sort order of events
    /// as the sync event does replace but not relocate the pending event.
    bool displayPendingEvent = true,

    /// Live byte progress of the (main) file upload: `(sent, total)`. Combined
    /// with a caller-supplied [txid] this lets the UI show a per-message upload
    /// progress line. The thumbnail upload is not reported (it is tiny).
    void Function(int sent, int total)? onProgress,

    /// Wird nach dem Upload abgewartet, bevor das Ereignis hinausgeht (mehrere
    /// Dateien: erst alle hochladen). Texte des Raums warten darauf nicht.
    Future<void> Function()? vorEreignis,
  }) async {
    txid ??= client.generateUniqueTransactionId();
    await client.database.storeFile(
      Uri(scheme: 'cache', host: 'file', path: txid),
      file.bytes,
      DateTime.now().millisecondsSinceEpoch,
    );
    if (thumbnail != null) {
      await client.database.storeFile(
        Uri(scheme: 'cache', host: 'thumbnail', path: txid),
        thumbnail.bytes,
        DateTime.now().millisecondsSinceEpoch,
      );
    }

    // Create a fake Event object as a placeholder for the uploading file:
    final syncUpdate = SyncUpdate(
      nextBatch: '',
      rooms: RoomsUpdate(
        join: {
          id: JoinedRoomUpdate(
            timeline: TimelineUpdate(
              events: [
                MatrixEvent(
                  content: {
                    'msgtype': file.msgType,
                    'body': file.name,
                    'filename': file.name,
                    'info': file.info,
                    ...?extraContent,
                  },
                  type: EventTypes.Message,
                  eventId: txid,
                  senderId: client.userID!,
                  originServerTs: DateTime.now(),
                  unsigned: {
                    messageSendingStatusKey: EventStatus.sending.intValue,
                    'transaction_id': txid,
                    ...FileSendRequestCredentials(
                      inReplyTo: inReplyTo?.eventId,
                      editEventId: editEventId,
                      shrinkImageMaxDimension: shrinkImageMaxDimension,
                      extraContent: extraContent,
                    ).toJson(),
                  },
                ),
              ],
            ),
          ),
        },
      ),
    );
    // Die Abbruch-Marke steht ab dem Platzhalter, nicht erst ab dem Upload:
    // Wer waehrend Vorschaubild, Serverabfrage oder Verschluesselung loescht,
    // bekam die Nachricht sonst zurueck — und sie ging hinaus (26.12.2026).
    final txidFest = txid;
    _laufendeUploads[txidFest] = false;
    Future<void> stand() async {
      if (_uploadAbgebrochen(txidFest)) throw const UploadAbgebrochen();
      await _handleFakeSync(syncUpdate);
    }

    MatrixFile uploadFile = file; // ignore: omit_local_variable_types
    MatrixFile? uploadThumbnail; // ignore: omit_local_variable_types
    EncryptedFile? encryptedFile;
    EncryptedFile? encryptedThumbnail;
    try {
      await stand();

      // computing the thumbnail in case we can
      if (file is MatrixImageFile &&
          (thumbnail == null || shrinkImageMaxDimension != null)) {
        syncUpdate
                .rooms!
                .join!
                .values
                .first
                .timeline!
                .events!
                .first
                .unsigned![fileSendingStatusKey] =
            FileSendingStatus.generatingThumbnail.name;
        try {
          thumbnail ??= await file.generateThumbnail(
            nativeImplementations: client.nativeImplementations,
            customImageResizer: client.customImageResizer,
          );
          if (shrinkImageMaxDimension != null) {
            file = await MatrixImageFile.shrink(
              bytes: file.bytes,
              name: file.name,
              maxDimension: shrinkImageMaxDimension,
              customImageResizer: client.customImageResizer,
              nativeImplementations: client.nativeImplementations,
            );
          }

          if (thumbnail != null && file.size < thumbnail.size) {
            thumbnail = null; // in this case, the thumbnail is not usefull
          }
        } catch (e, s) {
          Logs().e('Unable to shrink image before sending!', e, s);
        }
      }

      final customVideoThumbnailGenerator =
          client.customVideoThumbnailGenerator;
      if (file is MatrixVideoFile &&
          thumbnail == null &&
          customVideoThumbnailGenerator != null) {
        syncUpdate
                .rooms!
                .join!
                .values
                .first
                .timeline!
                .events!
                .first
                .unsigned![fileSendingStatusKey] =
            FileSendingStatus.generatingThumbnail.name;
        try {
          final videoThumbnail = await customVideoThumbnailGenerator(
            MatrixVideoThumbnailArguments(
              bytes: file.bytes,
              fileName: file.name,
              mimeType: file.mimeType,
            ),
          );
          if (videoThumbnail != null) {
            final thumbnailMimeType = videoThumbnail.mimeType;
            thumbnail = MatrixImageFile(
              bytes: videoThumbnail.bytes,
              name:
                  '${file.name}.thumbnail.${extensionFromMime(thumbnailMimeType ?? '') ?? 'jpg'}',
              mimeType: thumbnailMimeType,
              width: videoThumbnail.width,
              height: videoThumbnail.height,
              blurhash: videoThumbnail.blurhash,
            );
            await client.database.storeFile(
              Uri(scheme: 'cache', host: 'thumbnail', path: txid),
              thumbnail.bytes,
              DateTime.now().millisecondsSinceEpoch,
            );
            file = MatrixVideoFile(
              bytes: file.bytes,
              name: file.name,
              mimeType: file.mimeType,
              width: file.width ?? videoThumbnail.originalWidth,
              height: file.height ?? videoThumbnail.originalHeight,
              duration: file.duration ?? videoThumbnail.duration,
            );
            syncUpdate
                .rooms!
                .join!
                .values
                .first
                .timeline!
                .events!
                .first
                .content['info'] = {
              ...file.info,
              'thumbnail_info': thumbnail.info,
            };
          }
        } catch (e, s) {
          Logs().e('Unable to generate video thumbnail before sending!', e, s);
        }
      }

      // Check media config of the server before sending the file. Stop if the
      // Media config is unreachable or the file is bigger than the given maxsize.
      try {
        final mediaConfig = await client.getConfig();
        final maxMediaSize = mediaConfig.mUploadSize;
        if (maxMediaSize != null && maxMediaSize < file.bytes.lengthInBytes) {
          throw FileTooBigMatrixException(
            file.bytes.lengthInBytes,
            maxMediaSize,
          );
        }
      } catch (e) {
        Logs().d('Config error while sending file', e);
        syncUpdate
                .rooms!
                .join!
                .values
                .first
                .timeline!
                .events!
                .first
                .unsigned![messageSendingStatusKey] =
            EventStatus.error.intValue;
        await stand();
        rethrow;
      }

      // Nie still unverschlüsselt in einen verschlüsselten Raum (03.12.2026).
      final bool dateiVerschluesseln;
      try {
        dateiVerschluesseln = await dateiVerschluesselungErzwingen();
      } catch (_) {
        syncUpdate
                .rooms!
                .join!
                .values
                .first
                .timeline!
                .events!
                .first
                .unsigned![messageSendingStatusKey] =
            EventStatus.error.intValue;
        await stand();
        rethrow;
      }

      uploadFile = file;
      uploadThumbnail = thumbnail;
      if (dateiVerschluesseln) {
        syncUpdate
                .rooms!
                .join!
                .values
                .first
                .timeline!
                .events!
                .first
                .unsigned![fileSendingStatusKey] =
            FileSendingStatus.encrypting.name;
        await stand();
        // Encrypt in a background isolate (via nativeImplementations) so large
        // files do not freeze the UI.
        encryptedFile = await file.encrypt(
          nativeImplementations: client.nativeImplementations,
        );
        uploadFile = encryptedFile.toMatrixFile();

        if (thumbnail != null) {
          encryptedThumbnail = await thumbnail.encrypt(
            nativeImplementations: client.nativeImplementations,
          );
          uploadThumbnail = encryptedThumbnail.toMatrixFile();
        }
      }
      if (_uploadAbgebrochen(txidFest)) throw const UploadAbgebrochen();
    } on UploadAbgebrochen {
      // cancelSend() hat den Platzhalter schon entfernt.
      _laufendeUploads.remove(txidFest);
      for (final art in const ['file', 'thumbnail']) {
        await client.database.deleteFile(
          Uri(scheme: 'cache', host: art, path: txidFest),
        );
      }
      return null;
    } catch (_) {
      _laufendeUploads.remove(txidFest);
      rethrow;
    }
    Uri? uploadResp, thumbnailUploadResp;

    final timeoutDate = DateTime.now().add(client.sendTimelineEventTimeout);

    syncUpdate
            .rooms!
            .join!
            .values
            .first
            .timeline!
            .events!
            .first
            .unsigned![fileSendingStatusKey] =
        FileSendingStatus.uploading.name;
    while (uploadResp == null ||
        (uploadThumbnail != null && thumbnailUploadResp == null)) {
      try {
        uploadResp = await client.uploadContent(
          uploadFile.bytes,
          filename: uploadFile.name,
          contentType: uploadFile.mimeType,
          onProgress: onProgress,
          abgebrochen: () => _uploadAbgebrochen(txidFest),
        );
        thumbnailUploadResp = uploadThumbnail != null
            ? await client.uploadContent(
                uploadThumbnail.bytes,
                filename: uploadThumbnail.name,
                contentType: uploadThumbnail.mimeType,
              )
            : null;
      } on UploadAbgebrochen {
        _laufendeUploads.remove(txidFest);
        return null;
      } on MatrixException catch (_) {
        _laufendeUploads.remove(txidFest);
        syncUpdate
                .rooms!
                .join!
                .values
                .first
                .timeline!
                .events!
                .first
                .unsigned![messageSendingStatusKey] =
            EventStatus.error.intValue;
        await _handleFakeSync(syncUpdate);
        rethrow;
      } catch (_) {
        if (_uploadAbgebrochen(txidFest)) {
          _laufendeUploads.remove(txidFest);
          return null;
        }
        if (DateTime.now().isAfter(timeoutDate)) {
          syncUpdate
                  .rooms!
                  .join!
                  .values
                  .first
                  .timeline!
                  .events!
                  .first
                  .unsigned![messageSendingStatusKey] =
              EventStatus.error.intValue;
          await _handleFakeSync(syncUpdate);
          rethrow;
        }
        Logs().v('Send File into room failed. Try again...');
        await Future.delayed(Duration(seconds: 1));
      }
    }

    // Die Marke bleibt, solange gewartet wird: Sonst gaelte das Ereignis nach
    // Alter als gescheitert, und Loeschen griffe nicht mehr.
    try {
      await vorEreignis?.call();
      if (_uploadAbgebrochen(txidFest)) return null;
    } finally {
      _laufendeUploads.remove(txidFest);
    }

    // Send event
    final content = <String, dynamic>{
      'msgtype': file.msgType,
      'body': file.name,
      'filename': file.name,
      if (encryptedFile == null) 'url': uploadResp.toString(),
      if (encryptedFile != null)
        'file': {
          'url': uploadResp.toString(),
          'mimetype': file.mimeType,
          'v': 'v2',
          'key': {
            'alg': 'A256CTR',
            'ext': true,
            'k': encryptedFile.k,
            'key_ops': ['encrypt', 'decrypt'],
            'kty': 'oct',
          },
          'iv': encryptedFile.iv,
          'hashes': {'sha256': encryptedFile.sha256},
        },
      'info': {
        ...file.info,
        if (thumbnail != null && encryptedThumbnail == null)
          'thumbnail_url': thumbnailUploadResp.toString(),
        if (thumbnail != null && encryptedThumbnail != null)
          'thumbnail_file': {
            'url': thumbnailUploadResp.toString(),
            'mimetype': thumbnail.mimeType,
            'v': 'v2',
            'key': {
              'alg': 'A256CTR',
              'ext': true,
              'k': encryptedThumbnail.k,
              'key_ops': ['encrypt', 'decrypt'],
              'kty': 'oct',
            },
            'iv': encryptedThumbnail.iv,
            'hashes': {'sha256': encryptedThumbnail.sha256},
          },
        if (thumbnail != null) 'thumbnail_info': thumbnail.info,
        if (thumbnail?.blurhash != null &&
            ((file is MatrixImageFile && file.blurhash == null) ||
                file is MatrixVideoFile))
          'xyz.amorgan.blurhash': thumbnail!.blurhash,
      },
      ...?extraContent,
    };
    final eventId = await sendEvent(
      content,
      txid: txid,
      inReplyTo: inReplyTo,
      editEventId: editEventId,
      threadRootEventId: threadRootEventId,
      threadLastEventId: threadLastEventId,
      displayPendingEvent: displayPendingEvent,
    );
    await client.database.deleteFile(
      Uri(scheme: 'cache', host: 'file', path: txid),
    );
    if (thumbnail != null) {
      await client.database.deleteFile(
        Uri(scheme: 'cache', host: 'thumbnail', path: txid),
      );
    }
    return eventId;
  }

  /// Sendet eine Datei aus einem Bytestrom, ohne sie als Ganzes im Speicher
  /// zu halten — fuer grosse Dateien (Richtwert ab 64 MB) auf allen
  /// Plattformen, auch in verschluesselten Raeumen.
  ///
  /// Unterschiede zu [sendFileEvent]: kein Datenbank-Cache der Datei (eine
  /// abgebrochene Sendung wird nach einem Neustart nicht automatisch
  /// wiederholt), keine Bildverkleinerung, [thumbnail] nur als kleines
  /// [MatrixImageFile]. [oeffnen] liefert den Klartext jedes Mal neu von
  /// vorn; [laenge] ist die Klartext-Groesse in Byte. Der Rest (Platzhalter
  /// in der Zeitleiste, Ereignisinhalt mit `file`/`url`, Fortschritt) ist
  /// identisch, damit Empfaenger keinen Unterschied sehen (15.09.2026).
  Future<String?> sendFileEventStream({
    required String name,
    required int laenge,
    required Stream<List<int>> Function() oeffnen,
    String? mimeType,
    String? txid,
    Event? inReplyTo,
    String? editEventId,
    MatrixImageFile? thumbnail,
    Map<String, dynamic>? extraContent,
    String? threadRootEventId,
    String? threadLastEventId,
    bool displayPendingEvent = true,
    void Function(int sent, int total)? onProgress,

    /// Weitere Angaben fuer `info`, etwa `w`, `h` und `duration` eines
    /// Videos — schon am Platzhalter, damit die Blase gleich richtig steht.
    Map<String, dynamic>? infoZusatz,

    /// Wird nach dem Upload abgewartet, bevor das Ereignis hinausgeht (mehrere
    /// Dateien: erst alle hochladen). Texte des Raums warten darauf nicht.
    Future<void> Function()? vorEreignis,
  }) async {
    txid ??= client.generateUniqueTransactionId();
    if (_laufendeUploads.containsKey(txid)) {
      Logs().i('Upload zu $txid laeuft schon - kein zweiter');
      return null;
    }
    // Antwort und Bearbeitung sendet die App nie ueber diesen Weg; ihr Bezug
    // stuende nach einem Neustart nicht mehr im Auftrag.
    final aussen = inReplyTo == null && editEventId == null
        ? client.aussenUpload
        : null;
    var auftrag = aussen == null ? null : await _uploadAuftrag(txid);
    final mime = mimeType ?? lookupMimeType(name) ?? 'application/octet-stream';
    final msgType = mime.startsWith('image/')
        ? MessageTypes.Image
        : mime.startsWith('video/')
        ? MessageTypes.Video
        : mime.startsWith('audio/')
        ? MessageTypes.Audio
        : MessageTypes.File;
    final info = <String, dynamic>{
      ...?infoZusatz,
      'mimetype': mime,
      'size': laenge,
    };

    // Vorschaubild fuer die eigene Blase, solange gesendet wird (wie
    // [sendFileEvent]). Nach einem Fehler bleibt es fuer die rote Blase.
    final vorschauAblage = Uri(scheme: 'cache', host: 'thumbnail', path: txid);
    if (thumbnail != null) {
      try {
        await client.database.storeFile(
          vorschauAblage,
          thumbnail.bytes,
          DateTime.now().millisecondsSinceEpoch,
        );
      } catch (e, s) {
        Logs().w('Vorschaubild nicht abgelegt', e, s);
      }
    }
    Future<void> vorschauLoeschen() async {
      if (thumbnail == null) return;
      try {
        await client.database.deleteFile(vorschauAblage);
      } catch (e, s) {
        Logs().w('Vorschaubild nicht geloescht', e, s);
      }
    }

    final syncUpdate = SyncUpdate(
      nextBatch: '',
      rooms: RoomsUpdate(
        join: {
          id: JoinedRoomUpdate(
            timeline: TimelineUpdate(
              events: [
                MatrixEvent(
                  content: {
                    'msgtype': msgType,
                    'body': name,
                    'filename': name,
                    'info': info,
                    ...?extraContent,
                  },
                  type: EventTypes.Message,
                  eventId: txid,
                  senderId: client.userID!,
                  originServerTs: DateTime.now(),
                  unsigned: {
                    messageSendingStatusKey: EventStatus.sending.intValue,
                    'transaction_id': txid,
                    fileSendingStatusKey: FileSendingStatus.uploading.name,
                    if (auftrag != null) UploadAuftrag.feld: auftrag.toJson(),
                  },
                ),
              ],
            ),
          ),
        },
      ),
    );
    final txidFest = txid;

    Future<void> auftragMerken(UploadAuftrag? neu) async {
      // Geloescht: Der Platzhalter darf nicht wieder auftauchen.
      if (_uploadAbgebrochen(txid!)) {
        await _auftragErledigt(neu);
        throw const UploadAbgebrochen();
      }
      auftrag = neu;
      final unsigned = syncUpdate
          .rooms!
          .join!
          .values
          .first
          .timeline!
          .events!
          .first
          .unsigned!;
      if (neu == null) {
        unsigned.remove(UploadAuftrag.feld);
      } else {
        unsigned[UploadAuftrag.feld] = neu.toJson();
      }
      await _handleFakeSync(syncUpdate);
    }

    Future<void> fehlerMarkieren() async {
      syncUpdate
              .rooms!
              .join!
              .values
              .first
              .timeline!
              .events!
              .first
              .unsigned![messageSendingStatusKey] =
          EventStatus.error.intValue;
      await _handleFakeSync(syncUpdate);
    }

    // Nie still unverschlüsselt in einen verschlüsselten Raum (03.12.2026).
    // Die Abbruch-Marke steht vor dem Platzhalter (wie in [sendFileEvent]).
    final bool verschluesseln;
    _laufendeUploads[txidFest] = false;
    try {
      await _handleFakeSync(syncUpdate);
      verschluesseln = await dateiVerschluesselungErzwingen();
    } catch (_) {
      final geloescht = _uploadAbgebrochen(txidFest);
      _laufendeUploads.remove(txidFest);
      if (geloescht) return null;
      await fehlerMarkieren();
      rethrow;
    }
    final Uri mxc;
    var vorschau = const <String, Object?>{};
    VerschluesselungsMeta? meta;
    try {
      if (_uploadAbgebrochen(txidFest)) throw const UploadAbgebrochen();
      final vomSystem = aussen == null
          ? null
          : await _aussenHochladen(
              aussen,
              txid: txidFest,
              frueher: auftrag,
              merken: auftragMerken,
              name: name,
              mime: mime,
              laenge: laenge,
              oeffnen: oeffnen,
              verschluesseln: verschluesseln,
              thumbnail: thumbnail,
              wurzel: threadRootEventId,
              letztes: threadLastEventId,
              onProgress: onProgress,
            );
      if (vomSystem != null) {
        mxc = vomSystem;
        meta = auftrag!.meta;
        vorschau = auftrag!.vorschau;
      } else {
        final ergebnis = await gestreamtHochladen(
          client,
          oeffnen: oeffnen,
          laenge: laenge,
          verschluesseln: verschluesseln,
          filename: name,
          contentType: mime,
          onProgress: onProgress,
          abgebrochen: () => _uploadAbgebrochen(txidFest),
        );
        mxc = ergebnis.mxc;
        meta = ergebnis.verschluesselung;
        if (thumbnail != null) {
          vorschau = await _vorschauHochladen(
            thumbnail,
            txid: txidFest,
            verschluesseln: verschluesseln,
          );
        }
      }
      await vorEreignis?.call();
      // Vor dem `finally` pruefen: Es entfernt die Abbruch-Marke. Wer ganz am
      // Ende loescht, bekam die Nachricht sonst trotzdem gesendet.
      if (_uploadAbgebrochen(txidFest)) throw const UploadAbgebrochen();
    } on UploadAbgebrochen {
      // cancelSend() hat den Platzhalter bereits entfernt — nichts markieren.
      await vorschauLoeschen();
      await _auftragErledigt(auftrag);
      return null;
    } catch (_) {
      if (_uploadAbgebrochen(txidFest)) {
        await vorschauLoeschen();
        await _auftragErledigt(auftrag);
        return null;
      }
      await fehlerMarkieren();
      rethrow;
    } finally {
      _laufendeUploads.remove(txidFest);
    }

    final content = <String, dynamic>{
      'msgtype': msgType,
      'body': name,
      'filename': name,
      ...UploadAuftrag(
        kennung: '',
        laenge: laenge,
        mime: mime,
        meta: meta,
      ).dateiBlock(mxc),
      'info': {...info, ...vorschau},
      ...?extraContent,
    };
    final eventId = await sendEvent(
      content,
      txid: txid,
      inReplyTo: inReplyTo,
      editEventId: editEventId,
      threadRootEventId: threadRootEventId,
      threadLastEventId: threadLastEventId,
      displayPendingEvent: displayPendingEvent,
      unsignedZusatz: auftrag == null
          ? null
          : {UploadAuftrag.feld: auftrag!.toJson()},
    );
    if (eventId != null) {
      await vorschauLoeschen();
      await _auftragErledigt(auftrag);
    }
    return eventId;
  }

  Future<UploadAuftrag?> _uploadAuftrag(String txid) async => UploadAuftrag.aus(
    (await client.database.getEventById(
      txid,
      this,
    ))?.unsigned?[UploadAuftrag.feld],
  );

  Future<void> _auftragErledigt(UploadAuftrag? auftrag) async {
    if (auftrag == null) return;
    try {
      await client.aussenUpload?.erledigt(auftrag.kennung);
    } catch (e, s) {
      Logs().w('Upload-Auftrag nicht abgeraeumt', e, s);
    }
  }

  /// Laedt [thumbnail] hoch und liefert die Felder fuer `info` — leer, wenn
  /// es nicht gelingt: Das Vorschaubild darf die Datei nie mitreissen (sonst
  /// ginge sie noch einmal von vorn hinaus).
  Future<Map<String, Object?>> _vorschauHochladen(
    MatrixImageFile thumbnail, {
    required String txid,
    required bool verschluesseln,
    int versuche = 3,
  }) async {
    MatrixFile hochzuladen = thumbnail;
    EncryptedFile? chiffrat;
    if (verschluesseln) {
      chiffrat = await thumbnail.encrypt(
        nativeImplementations: client.nativeImplementations,
      );
      hochzuladen = chiffrat.toMatrixFile();
    }
    for (var nr = 1; nr <= versuche; nr++) {
      if (_uploadAbgebrochen(txid)) break;
      try {
        final adresse = await client
            .uploadContent(
              hochzuladen.bytes,
              filename: hochzuladen.name,
              contentType: hochzuladen.mimeType,
            )
            .timeout(stilleGrenze);
        return {
          if (chiffrat == null) 'thumbnail_url': adresse.toString(),
          if (chiffrat != null)
            'thumbnail_file': UploadAuftrag(
              kennung: '',
              laenge: 0,
              mime: thumbnail.mimeType,
              meta: VerschluesselungsMeta(
                k: chiffrat.k,
                iv: chiffrat.iv,
                sha256: chiffrat.sha256,
              ),
            ).dateiBlock(adresse)['file'],
          'thumbnail_info': thumbnail.info,
          'xyz.amorgan.blurhash': ?thumbnail.blurhash,
        };
      } catch (e, s) {
        Logs().w('Vorschaubild nicht hochgeladen (Versuch $nr)', e, s);
        if (nr < versuche) {
          await Future<void>.delayed(const Duration(seconds: 2));
        }
      }
    }
    return const {};
  }

  /// Upload durch das Betriebssystem ([AussenUpload]). Ein frueherer Auftrag
  /// derselben Transaktion wird fortgesetzt — nach einem Neustart, einem
  /// Netzfehler oder „Erneut senden“ geht die Datei nicht noch einmal hinaus,
  /// wenn sie schon oben ist. `null`: Weg nicht moeglich, die App laedt selbst.
  Future<Uri?> _aussenHochladen(
    AussenUpload aussen, {
    required String txid,
    required UploadAuftrag? frueher,
    required Future<void> Function(UploadAuftrag? auftrag) merken,
    required String name,
    required String mime,
    required int laenge,
    required Stream<List<int>> Function() oeffnen,
    required bool verschluesseln,
    required MatrixImageFile? thumbnail,
    String? wurzel,
    String? letztes,
    void Function(int sent, int total)? onProgress,
  }) async {
    var auftrag = frueher;
    if (auftrag != null &&
        (auftrag.laenge != laenge ||
            (auftrag.meta != null) != verschluesseln ||
            !await aussen.bereit(auftrag.kennung, laenge))) {
      await _auftragErledigt(auftrag);
      auftrag = null;
    }
    if (auftrag == null) {
      final zufall = Random.secure();
      final neu = UploadAuftrag(
        kennung: List.generate(
          16,
          (_) => zufall.nextInt(256).toRadixString(16).padLeft(2, '0'),
        ).join(),
        laenge: laenge,
        mime: mime,
      );
      try {
        final ordner = await aussen.ordner(
          neu.kennung,
          raum: id,
          txid: txid,
          nutzer: client.userID!,
        );
        final meta = await uploadDateiSchreiben(
          '$ordner/${AussenUpload.dateiName}',
          oeffnen: oeffnen,
          laenge: laenge,
          verschluesseln: verschluesseln,
          abgebrochen: () => _uploadAbgebrochen(txid),
        );
        auftrag = UploadAuftrag(
          kennung: neu.kennung,
          laenge: laenge,
          mime: mime,
          meta: meta,
          wurzel: wurzel,
          letztes: letztes,
        );
      } on UploadAbgebrochen {
        await _auftragErledigt(neu);
        rethrow;
      } catch (e, s) {
        Logs().w('Upload durch das System nicht moeglich', e, s);
        await _auftragErledigt(neu);
        await merken(null);
        return null;
      }
      await merken(auftrag);
    }
    // Vor der Datei, solange die App sicher laeuft: Nach einem Neustart
    // laesst sich das Bild nicht mehr nachreichen.
    if (thumbnail != null && auftrag.vorschau.isEmpty) {
      auftrag.vorschau = await _vorschauHochladen(
        thumbnail,
        txid: txid,
        verschluesseln: verschluesseln,
        versuche: 1,
      );
      if (auftrag.vorschau.isNotEmpty) await merken(auftrag);
    }
    final Uri mxc;
    try {
      mxc = await _auftragHochladen(aussen, auftrag, txid, name, onProgress);
    } on AussenUploadNichtMoeglich catch (e, s) {
      Logs().w('Upload durch das System nicht moeglich', e, s);
      await _auftragErledigt(auftrag);
      await merken(null);
      return null;
    }
    if (thumbnail != null && auftrag.vorschau.isEmpty) {
      auftrag.vorschau = await _vorschauHochladen(
        thumbnail,
        txid: txid,
        verschluesseln: verschluesseln,
      );
      if (auftrag.vorschau.isNotEmpty) await merken(auftrag);
    }
    return mxc;
  }

  Future<Uri> _auftragHochladen(
    AussenUpload aussen,
    UploadAuftrag auftrag,
    String txid,
    String name,
    void Function(int sent, int total)? onProgress,
  ) async {
    Future<Uri> versuch() => aussen.hochladen(
      auftrag.kennung,
      ziel: client.resolveApiUri(
        Uri(
          path: '_matrix/media/v3/upload',
          queryParameters: {'filename': auftrag.meta == null ? name : 'crypt'},
        ),
      ),
      bearer: client.bearerToken!,
      contentType: auftrag.meta == null
          ? auftrag.mime
          : 'application/octet-stream',
      laenge: auftrag.laenge,
      onProgress: onProgress,
      abgebrochen: () => _uploadAbgebrochen(txid),
    );
    await client.ensureNotSoftLoggedOut();
    final zeichen = client.bearerToken;
    try {
      return await versuch();
    } on MatrixException catch (e) {
      // Der Upload lief laenger, als das Zugriffszeichen galt.
      if (e.error != MatrixError.M_UNKNOWN_TOKEN) rethrow;
      if (client.bearerToken == zeichen) {
        await client.ensureNotSoftLoggedOut(const Duration(days: 3650));
      }
      if (client.bearerToken == zeichen) rethrow;
      return versuch();
    }
  }

  /// Setzt den Upload zu [txid] nach einem Neustart fort und sendet das
  /// Ereignis unter derselben Transaktions-ID. `null`: nichts zu tun (schon
  /// gesendet, geloescht, laeuft bereits) oder nicht gesendet. Bei einem
  /// Fehler ist die Blase rot, und der Fehler kommt als Ausnahme.
  Future<String?> uploadFortsetzen(
    String txid, {
    void Function(int sent, int total)? onProgress,
  }) async {
    final aussen = client.aussenUpload;
    if (aussen == null ||
        _laufendeUploads.containsKey(txid) ||
        sendingQueueEventsByTxId.contains(txid)) {
      return null;
    }
    _laufendeUploads[txid] = false;
    try {
      final ereignis = await client.database.getEventById(txid, this);
      final auftrag = UploadAuftrag.aus(
        ereignis?.unsigned?[UploadAuftrag.feld],
      );
      if (ereignis == null || ereignis.status.isSent || auftrag == null) {
        return null;
      }
      Future<void> stand(EventStatus status) => _handleFakeSync(
        SyncUpdate(
          nextBatch: '',
          rooms: RoomsUpdate(
            join: {
              id: JoinedRoomUpdate(
                timeline: TimelineUpdate(
                  events: [
                    MatrixEvent(
                      content: ereignis.content,
                      type: ereignis.type,
                      eventId: txid,
                      senderId: ereignis.senderId,
                      originServerTs: ereignis.originServerTs,
                      unsigned: {
                        ...?ereignis.unsigned,
                        messageSendingStatusKey: status.intValue,
                        'transaction_id': txid,
                      },
                    ),
                  ],
                ),
              ),
            },
          ),
        ),
      );
      final inhalt = ereignis.content.copy();
      final datei = inhalt['file'];
      final hatAdresse =
          inhalt['url'] is String || datei is Map && datei['url'] is String;
      if (!hatAdresse) {
        await stand(EventStatus.sending);
        try {
          if (encrypted && auftrag.meta == null) {
            throw VerschluesselungNichtBereit(id);
          }
          if (!await aussen.bereit(auftrag.kennung, auftrag.laenge)) {
            throw StateError('Datei des Upload-Auftrags fehlt');
          }
          final mxc = await _auftragHochladen(
            aussen,
            auftrag,
            txid,
            inhalt.tryGet<String>('filename') ?? 'datei',
            onProgress,
          );
          if (_uploadAbgebrochen(txid)) throw const UploadAbgebrochen();
          final info = inhalt['info'];
          inhalt
            ..addAll(auftrag.dateiBlock(mxc))
            ..['info'] = {if (info is Map) ...info, ...auftrag.vorschau};
        } catch (_) {
          if (_uploadAbgebrochen(txid)) {
            await _auftragErledigt(auftrag);
            return null;
          }
          await stand(EventStatus.error);
          rethrow;
        }
      }
      final eventId = await sendEvent(
        inhalt,
        txid: txid,
        // Beim zweiten Mal steht der Bezug schon im Inhalt.
        threadRootEventId: hatAdresse ? null : auftrag.wurzel,
        threadLastEventId: hatAdresse ? null : auftrag.letztes,
        unsignedZusatz: {UploadAuftrag.feld: auftrag.toJson()},
      );
      if (eventId != null) {
        await _auftragErledigt(auftrag);
        await client.database.deleteFile(
          Uri(scheme: 'cache', host: 'thumbnail', path: txid),
        );
      }
      return eventId;
    } finally {
      _laufendeUploads.remove(txid);
    }
  }

  /// Calculates how secure the communication is. When all devices are blocked or
  /// verified, then this returns [EncryptionHealthState.allVerified]. When at
  /// least one device is not verified, then it returns
  /// [EncryptionHealthState.unverifiedDevices]. Apps should display this health
  /// state next to the input text field to inform the user about the current
  /// encryption security level.
  Future<EncryptionHealthState> calcEncryptionHealthState() async {
    final users = await requestParticipants();
    users.removeWhere(
      (u) =>
          !{Membership.invite, Membership.join}.contains(u.membership) ||
          !client.userDeviceKeys.containsKey(u.id),
    );

    if (users.any(
      (u) =>
          client.userDeviceKeys[u.id]!.verified != UserVerifiedStatus.verified,
    )) {
      return EncryptionHealthState.unverifiedDevices;
    }

    return EncryptionHealthState.allVerified;
  }

  Future<String?> _sendContent(
    String type,
    Map<String, dynamic> content, {
    String? txid,
  }) async {
    txid ??= client.generateUniqueTransactionId();

    // Agent-Ecosystem (03.12.2026, Sicherheitskorrektur): nie Klartext in einen
    // verschlüsselten Raum. Upstream sendete hier unverschlüsselt, sobald die
    // Verschlüsselung des Clients nicht bereit war (`encrypted &&
    // client.encryptionEnabled` ergab falsch). Jetzt: unvollständigen Raumzustand
    // erst nachladen, dann verschlüsseln oder abbrechen.
    if (!encrypted && partial) {
      await postLoad();
    }
    if (encrypted && !client.encryptionEnabled) {
      throw VerschluesselungNichtBereit(id);
    }
    final mustEncrypt = encrypted;

    final sendMessageContent = mustEncrypt
        ? await client.encryption!.encryptGroupMessagePayload(
            id,
            content,
            type: type,
          )
        : content;

    return await client.sendMessage(
      id,
      sendMessageContent.containsKey('ciphertext')
          ? EventTypes.Encrypted
          : type,
      txid,
      sendMessageContent,
    );
  }

  String _stripBodyFallback(String body) {
    if (body.startsWith('> <@')) {
      var temp = '';
      var inPrefix = true;
      for (final l in body.split('\n')) {
        if (inPrefix && (l.isEmpty || l.startsWith('> '))) {
          continue;
        }

        inPrefix = false;
        temp += temp.isEmpty ? l : ('\n$l');
      }

      return temp;
    } else {
      return body;
    }
  }

  /// Sends an event to this room with this json as a content. Returns the
  /// event ID generated from the server.
  /// It uses list of completer to make sure events are sending in a row.
  Future<String?> sendEvent(
    Map<String, dynamic> content, {
    String type = EventTypes.Message,
    String? txid,
    Event? inReplyTo,
    String? editEventId,
    String? threadRootEventId,
    String? threadLastEventId,

    /// Displays an event in the timeline with the transaction ID as the event
    /// ID and a status of SENDING, SENT or ERROR until it gets replaced by
    /// the sync event. Using this can display a different sort order of events
    /// as the sync event does replace but not relocate the pending event.
    bool displayPendingEvent = true,

    /// Weitere Felder fuer `unsigned` des eigenen Platzhalters.
    Map<String, Object?>? unsignedZusatz,
  }) async {
    // Create new transaction id
    final String messageID;
    if (txid == null) {
      messageID = client.generateUniqueTransactionId();
    } else {
      messageID = txid;
    }

    if (inReplyTo != null) {
      var replyText =
          '<${inReplyTo.senderId}> ${_stripBodyFallback(inReplyTo.body)}';
      replyText = replyText.split('\n').map((line) => '> $line').join('\n');
      content['format'] = 'org.matrix.custom.html';
      // be sure that we strip any previous reply fallbacks
      final replyHtml =
          (inReplyTo.formattedText.isNotEmpty
                  ? inReplyTo.formattedText
                  : htmlEscape.convert(inReplyTo.body).replaceAll('\n', '<br>'))
              .replaceAll(
                RegExp(
                  r'<mx-reply>.*</mx-reply>',
                  caseSensitive: false,
                  multiLine: false,
                  dotAll: true,
                ),
                '',
              );
      final repliedHtml =
          content.tryGet<String>('formatted_body') ??
          htmlEscape
              .convert(content.tryGet<String>('body') ?? '')
              .replaceAll('\n', '<br>');
      content['formatted_body'] =
          '<mx-reply><blockquote><a href="https://matrix.to/#/${inReplyTo.roomId!}/${inReplyTo.eventId}">In reply to</a> <a href="https://matrix.to/#/${inReplyTo.senderId}">${inReplyTo.senderId}</a><br>$replyHtml</blockquote></mx-reply>$repliedHtml';
      // We escape all @room-mentions here to prevent accidental room pings when an admin
      // replies to a message containing that!
      content['body'] =
          '${replyText.replaceAll('@room', '@\u200broom')}\n\n${content.tryGet<String>('body') ?? ''}';
      content['m.relates_to'] = {
        'm.in_reply_to': {'event_id': inReplyTo.eventId},
      };
    }

    if (threadRootEventId != null) {
      content['m.relates_to'] = {
        'event_id': threadRootEventId,
        'rel_type': RelationshipTypes.thread,
        'is_falling_back': inReplyTo == null,
        if (inReplyTo != null) ...{
          'm.in_reply_to': {'event_id': inReplyTo.eventId},
        } else ...{
          if (threadLastEventId != null)
            'm.in_reply_to': {'event_id': threadLastEventId},
        },
      };
    }

    if (editEventId != null) {
      final newContent = content.copy();
      content['m.new_content'] = newContent;
      content['m.relates_to'] = {
        'event_id': editEventId,
        'rel_type': RelationshipTypes.edit,
      };
      if (content['body'] is String) {
        content['body'] = '* ${content['body']}';
      }
      if (content['formatted_body'] is String) {
        content['formatted_body'] = '* ${content['formatted_body']}';
      }
    }
    final sentDate = DateTime.now();
    final syncUpdate = SyncUpdate(
      nextBatch: '',
      rooms: RoomsUpdate(
        join: {
          id: JoinedRoomUpdate(
            timeline: TimelineUpdate(
              events: [
                MatrixEvent(
                  content: content,
                  type: type,
                  eventId: messageID,
                  senderId: client.userID!,
                  originServerTs: sentDate,
                  unsigned: {
                    ...?unsignedZusatz,
                    messageSendingStatusKey: EventStatus.sending.intValue,
                    'transaction_id': messageID,
                  },
                ),
              ],
            ),
          ),
        },
      ),
    );
    // we need to add the transaction ID to the set of events that are currently queued to be sent
    // even before the fake sync is called, so that the event constructor can check if the event is in the sending state
    sendingQueueEventsByTxId.add(messageID);
    if (displayPendingEvent) await _handleFakeSync(syncUpdate);
    final completer = Completer();
    sendingQueue.add(completer);
    while (sendingQueue.first != completer) {
      await sendingQueue.first.future;
    }

    final timeoutDate = DateTime.now().add(client.sendTimelineEventTimeout);
    // Send the text and on success, store and display a *sent* event.
    String? res;

    while (res == null) {
      try {
        res = await _sendContent(type, content, txid: messageID);
      } catch (e, s) {
        if (e is MatrixException &&
            e.retryAfterMs != null &&
            !DateTime.now()
                .add(Duration(milliseconds: e.retryAfterMs!))
                .isAfter(timeoutDate)) {
          Logs().w(
            'Ratelimited while sending message, waiting for ${e.retryAfterMs}ms',
          );
          await Future.delayed(Duration(milliseconds: e.retryAfterMs!));
        } else if (e is MatrixException ||
            e is EventTooLarge ||
            // nicht wiederholen: die Nachricht wird als fehlgeschlagen markiert
            // (Rückgabe null), nie im Klartext gesendet
            e is VerschluesselungNichtBereit ||
            DateTime.now().isAfter(timeoutDate)) {
          Logs().w('Problem while sending message', e, s);
          syncUpdate
                  .rooms!
                  .join!
                  .values
                  .first
                  .timeline!
                  .events!
                  .first
                  .unsigned![messageSendingStatusKey] =
              EventStatus.error.intValue;
          if (displayPendingEvent) await _handleFakeSync(syncUpdate);
          completer.complete();
          sendingQueue.remove(completer);
          sendingQueueEventsByTxId.remove(messageID);
          if (e is EventTooLarge ||
              (e is MatrixException && e.error == MatrixError.M_FORBIDDEN)) {
            rethrow;
          }
          return null;
        } else {
          Logs().w(
            'Problem while sending message: $e Try again in 1 seconds...',
          );
          await Future.delayed(Duration(seconds: 1));
        }
      }
    }
    syncUpdate
            .rooms!
            .join!
            .values
            .first
            .timeline!
            .events!
            .first
            .unsigned![messageSendingStatusKey] =
        EventStatus.sent.intValue;
    syncUpdate.rooms!.join!.values.first.timeline!.events!.first
      ..eventId = res
      ..unsigned!.removeWhere(
        (k, _) => unsignedZusatz?.containsKey(k) ?? false,
      );
    if (displayPendingEvent) await _handleFakeSync(syncUpdate);
    completer.complete();
    sendingQueue.remove(completer);
    sendingQueueEventsByTxId.remove(messageID);
    return res;
  }

  /// Call the Matrix API to join this room if the user is not already a member.
  /// If this room is intended to be a direct chat, the direct chat flag will
  /// automatically be set.
  Future<void> join({
    /// In case of the room is not found on the server, the client leaves the
    /// room and rethrows the exception.
    bool leaveIfNotFound = true,
  }) async {
    final dmId = directChatMatrixID;
    try {
      // If this is a DM, mark it as a DM first, because otherwise the current member
      // event might be the join event already and there is also a race condition there for SDK users.
      if (dmId != null) await addToDirectChat(dmId);

      // now join
      await client.joinRoomById(id);
    } on MatrixException catch (exception) {
      if (dmId != null) await removeFromDirectChat();
      if (leaveIfNotFound &&
          membership == Membership.invite &&
          // Right now Synapse responses with `M_UNKNOWN` when the room can not
          // be found. This is the case for example when User A invites User B
          // to a direct chat and then User A leaves the chat before User B
          // joined.
          // See: https://github.com/element-hq/synapse/issues/1533
          exception.error == MatrixError.M_UNKNOWN) {
        await leave();
      }
      rethrow;
    }
    return;
  }

  /// Call the Matrix API to leave this room. If this room is set as a direct
  /// chat, this will be removed too.
  Future<void> leave() async {
    try {
      await client.leaveRoom(id);
    } on MatrixException catch (e, s) {
      if ([MatrixError.M_NOT_FOUND, MatrixError.M_UNKNOWN].contains(e.error)) {
        Logs().w(
          'Unable to leave room. Deleting manually from database...',
          e,
          s,
        );
        await _handleFakeSync(
          SyncUpdate(
            nextBatch: '',
            rooms: RoomsUpdate(leave: {id: LeftRoomUpdate()}),
          ),
        );
      }
      rethrow;
    }
    return;
  }

  /// Call the Matrix API to forget this room if you already left it.
  Future<void> forget() async {
    await client.database.forgetRoom(id);
    await client.forgetRoom(id);
    // Update archived rooms, otherwise an archived room may still be in the
    // list after a forget room call
    final roomIndex = client.archivedRooms.indexWhere((r) => r.room.id == id);
    if (roomIndex != -1) {
      client.archivedRooms.removeAt(roomIndex);
    }
    return;
  }

  /// Call the Matrix API to kick a user from this room.
  Future<void> kick(String userID) => client.kick(id, userID);

  /// Call the Matrix API to ban a user from this room.
  Future<void> ban(String userID) => client.ban(id, userID);

  /// Call the Matrix API to unban a banned user from this room.
  Future<void> unban(String userID) => client.unban(id, userID);

  /// Set the power level of the user with the [userID] to the value [power].
  /// Returns the event ID of the new state event. If there is no known
  /// power level event, there might something broken and this returns null.
  /// Please note, that you need to await the power level state from sync before
  /// the changes are actually applied. Especially if you want to set multiple
  /// power levels at once, you need to await each change in the sync, to not
  /// override those.
  Future<String> setPower(String userId, int power) async {
    final powerLevelMapCopy =
        getState(EventTypes.RoomPowerLevels)?.content.copy() ?? {};

    var users = powerLevelMapCopy['users'];

    if (users is! Map<String, Object?>) {
      if (users != null) {
        Logs().v(
          'Repairing Power Level "users" has the wrong type "${powerLevelMapCopy['users'].runtimeType}"',
        );
      }
      users = powerLevelMapCopy['users'] = <String, Object?>{};
    }

    users[userId] = power;

    return await client.setRoomStateWithKey(
      id,
      EventTypes.RoomPowerLevels,
      '',
      powerLevelMapCopy,
    );
  }

  /// Call the Matrix API to invite a user to this room.
  Future<void> invite(String userID, {String? reason}) =>
      client.inviteUser(id, userID, reason: reason);

  /// Request more previous events from the server. [historyCount] defines how many events should
  /// be received maximum. When the request is answered, [onHistoryReceived] will be triggered **before**
  /// the historical events will be published in the onEvent stream. [filter] allows you to specify a
  /// [StateFilter] object to filter the events, which can include various criteria such as event types
  /// (e.g., [EventTypes.Message]) and other state-related filters. The [StateFilter] object will have
  /// [lazyLoadMembers] set to true by default, but this can be overridden.
  /// Returns the actual count of received timeline events.
  Future<int> requestHistory({
    int historyCount = defaultHistoryCount,
    void Function()? onHistoryReceived,
    direction = Direction.b,
    StateFilter? filter,
  }) async {
    final prev_batch = this.prev_batch;

    final storeInDatabase = !isArchived;

    // Ensure stateFilter is not null and set lazyLoadMembers to true if not already set
    filter ??= StateFilter(lazyLoadMembers: true);
    filter.lazyLoadMembers ??= true;

    if (prev_batch == null) {
      throw 'Tried to request history without a prev_batch token';
    }
    final resp = await client.getRoomEvents(
      id,
      direction,
      from: prev_batch,
      limit: historyCount,
      filter: jsonEncode(filter.toJson()),
    );

    if (onHistoryReceived != null) onHistoryReceived();

    Future<void> loadFn() async {
      if (!((resp.chunk.isNotEmpty) && resp.end != null)) return;

      await client.handleSync(
        SyncUpdate(
          nextBatch: '',
          rooms: RoomsUpdate(
            join: membership == Membership.join
                ? {
                    id: JoinedRoomUpdate(
                      state: resp.state,
                      timeline: TimelineUpdate(
                        limited: false,
                        events: direction == Direction.b
                            ? resp.chunk
                            : resp.chunk.reversed.toList(),
                        prevBatch: direction == Direction.b
                            ? resp.end
                            : resp.start,
                      ),
                    ),
                  }
                : null,
            leave: membership != Membership.join
                ? {
                    id: LeftRoomUpdate(
                      state: resp.state,
                      timeline: TimelineUpdate(
                        limited: false,
                        events: direction == Direction.b
                            ? resp.chunk
                            : resp.chunk.reversed.toList(),
                        prevBatch: direction == Direction.b
                            ? resp.end
                            : resp.start,
                      ),
                    ),
                  }
                : null,
          ),
        ),
        direction: direction,
      );
    }

    await client.database.transaction(() async {
      if (storeInDatabase && direction == Direction.b) {
        this.prev_batch = resp.end;
        await client.database.setRoomPrevBatch(resp.end, id, client);
      }
      await loadFn();
    });

    return resp.chunk.length;
  }

  /// Sets this room as a direct chat for this user if not already.
  Future<void> addToDirectChat(String userID) async {
    final dmRooms = List<String>.from(client.directChats[userID] ?? []);
    if (dmRooms.contains(id)) {
      Logs().d('Already a direct chat.');
      return;
    }

    dmRooms.add(id);

    await client.setAccountData(client.userID!, 'm.direct', {
      ...client.directChats,
      userID: dmRooms,
    });
    return;
  }

  /// Removes this room from all direct chat tags.
  Future<void> removeFromDirectChat() async {
    final directChats = client.directChats.copy();
    for (final k in directChats.keys) {
      final directChat = directChats[k];
      if (directChat is List && directChat.contains(id)) {
        directChat.remove(id);
      }
    }

    directChats.removeWhere((_, v) => v is List && v.isEmpty);

    if (directChats == client.directChats) {
      return;
    }

    await client.setAccountData(client.userID!, 'm.direct', directChats);
    return;
  }

  /// Get the user fully read marker
  @Deprecated('Use fullyRead marker')
  String? get userFullyReadMarker => fullyRead;

  bool get isFederated =>
      getState(EventTypes.RoomCreate)?.content.tryGet<bool>('m.federate') ??
      true;

  /// Sets the position of the read marker for a given room, and optionally the
  /// read receipt's location.
  /// If you set `public` to false, only a private receipt will be sent. A private receipt is always sent if `mRead` is set. If no value is provided, the default from the `client` is used.
  /// You can leave out the `eventId`, which will not update the read marker but just send receipts, but there are few cases where that makes sense.
  Future<void> setReadMarker(
    String? eventId, {
    String? mRead,
    bool? public,
  }) async {
    await client.setReadMarker(
      id,
      mFullyRead: eventId,
      mRead: (public ?? client.receiptsPublicByDefault) ? mRead : null,
      // we always send the private receipt, because there is no reason not to.
      mReadPrivate: mRead,
    );
    return;
  }

  Future<TimelineChunk?> getEventContext(String eventId) async {
    final resp = await client.getEventContext(
      id,
      eventId,
      limit: Room.defaultHistoryCount,
      // filter: jsonEncode(StateFilter(lazyLoadMembers: true).toJson()),
    );

    final events = [
      if (resp.eventsAfter != null) ...resp.eventsAfter!.reversed,
      if (resp.event != null) resp.event!,
      if (resp.eventsBefore != null) ...resp.eventsBefore!,
    ].map((e) => Event.fromMatrixEvent(e, this)).toList();

    // Try again to decrypt encrypted events but don't update the database.
    if (encrypted && client.encryptionEnabled) {
      for (var i = 0; i < events.length; i++) {
        if (events[i].type == EventTypes.Encrypted &&
            events[i].content['can_request_session'] == true) {
          events[i] = await client.encryption!.decryptRoomEvent(events[i]);
        }
      }
    }

    final chunk = TimelineChunk(
      nextBatch: resp.end ?? '',
      prevBatch: resp.start ?? '',
      events: events,
    );

    return chunk;
  }

  /// This API updates the marker for the given receipt type to the event ID
  /// specified. In general you want to use `setReadMarker` instead to set private
  /// and public receipt as well as the marker at the same time.
  @Deprecated(
    'Use setReadMarker with mRead set instead. That allows for more control and there are few cases to not send a marker at the same time.',
  )
  Future<void> postReceipt(
    String eventId, {
    ReceiptType type = ReceiptType.mRead,
  }) async {
    await client.postReceipt(id, ReceiptType.mRead, eventId);
    return;
  }

  /// Is the room archived
  bool get isArchived => membership == Membership.leave;

  /// Creates a timeline from the store. Returns a [Timeline] object. If you
  /// just want to update the whole timeline on every change, use the [onUpdate]
  /// callback. For updating only the parts that have changed, use the
  /// [onChange], [onRemove], [onInsert] and the [onHistoryReceived] callbacks.
  /// This method can also retrieve the timeline at a specific point by setting
  /// the [eventContextId]
  Future<Timeline> getTimeline({
    void Function(int index)? onChange,
    void Function(int index)? onRemove,
    void Function(int insertID)? onInsert,
    void Function()? onNewEvent,
    void Function()? onUpdate,
    String? eventContextId,
    int? limit = Room.defaultHistoryCount,
  }) async {
    await postLoad();

    var events = <Event>[];

    if (!isArchived) {
      await client.database.transaction(() async {
        events = await client.database.getEventList(this, limit: limit);
      });
    } else {
      final archive = client.getArchiveRoomFromCache(id);
      events = archive?.timeline.events.toList() ?? [];
      for (var i = 0; i < events.length; i++) {
        // Try to decrypt encrypted events but don't update the database.
        if (encrypted && client.encryptionEnabled) {
          if (events[i].type == EventTypes.Encrypted) {
            events[i] = await client.encryption!.decryptRoomEvent(events[i]);
          }
        }
      }
    }

    var chunk = TimelineChunk(events: events);
    // Load the timeline arround eventContextId if set
    if (eventContextId != null) {
      if (!events.any((Event event) => event.eventId == eventContextId)) {
        chunk =
            await getEventContext(eventContextId) ?? TimelineChunk(events: []);
      }
    }

    final timeline = Timeline(
      room: this,
      chunk: chunk,
      onChange: onChange,
      onRemove: onRemove,
      onInsert: onInsert,
      onNewEvent: onNewEvent,
      onUpdate: onUpdate,
    );

    // Fetch all users from database we have got here.
    if (eventContextId == null) {
      final userIds = events.map((event) => event.senderId).toSet();
      for (final userId in userIds) {
        if (getState(EventTypes.RoomMember, userId) != null) continue;
        final dbUser = await client.database.getUser(userId, this);
        if (dbUser != null) setState(dbUser);
      }
    }

    // Try again to decrypt encrypted events and update the database.
    if (encrypted && client.encryptionEnabled) {
      // decrypt messages
      for (var i = 0; i < chunk.events.length; i++) {
        if (chunk.events[i].type == EventTypes.Encrypted) {
          if (eventContextId != null) {
            // for the fragmented timeline, we don't cache the decrypted
            //message in the database
            chunk.events[i] = await client.encryption!.decryptRoomEvent(
              chunk.events[i],
            );
          } else {
            // else, we need the database
            await client.database.transaction(() async {
              for (var i = 0; i < chunk.events.length; i++) {
                if (chunk.events[i].content['can_request_session'] == true) {
                  chunk.events[i] = await client.encryption!.decryptRoomEvent(
                    chunk.events[i],
                    store: !isArchived,
                    updateType: EventUpdateType.history,
                  );
                }
              }
            });
          }
        }
      }
    }

    // Fetch poll responses for fragmented timelines after decryption so
    // encrypted poll start events are visible as poll events.
    if (eventContextId != null) {
      await Future.wait(
        chunk.events
            .where((event) => event.type == PollEventContent.startType)
            .map(
              (event) => timeline.fetchAggregatedEvents(
                event.eventId,
                RelationshipTypes.reference,
              ),
            ),
      );
    }

    return timeline;
  }

  /// Returns all participants for this room. With lazy loading this
  /// list may not be complete. Use [requestParticipants] in this
  /// case.
  /// List `membershipFilter` defines with what membership do you want the
  /// participants, default set to
  /// [[Membership.join, Membership.invite, Membership.knock]]
  List<User> getParticipants([
    List<Membership> membershipFilter = const [
      Membership.join,
      Membership.invite,
      Membership.knock,
    ],
  ]) {
    final members = states[EventTypes.RoomMember];
    if (members != null) {
      return members.entries
          .where((entry) => entry.value.type == EventTypes.RoomMember)
          .map((entry) => entry.value.asUser(this))
          .where((user) => membershipFilter.contains(user.membership))
          .toList();
    }
    return <User>[];
  }

  /// Request the full list of participants from the server. The local list
  /// from the store is not complete if the client uses lazy loading.
  /// List `membershipFilter` defines with what membership do you want the
  /// participants, default set to
  /// [[Membership.join, Membership.invite, Membership.knock]]
  /// Set [cache] to `false` if you do not want to cache the users in memory
  /// for this session which is highly recommended for large public rooms.
  /// By default users are only cached in encrypted rooms as encrypted rooms
  /// need a full member list.
  Future<List<User>> requestParticipants([
    List<Membership> membershipFilter = const [
      Membership.join,
      Membership.invite,
      Membership.knock,
    ],
    bool suppressWarning = false,
    bool? cache,
    bool enforceFetchFromServer = false,
  ]) async {
    if (!participantListComplete || partial) {
      // we aren't fully loaded, maybe the users are in the database
      // We always need to check the database in the partial case, since state
      // events won't get written to memory in this case and someone new could
      // have joined, while someone else left, which might lead to the same
      // count in the completeness check.
      final users = await client.database.getUsers(this);
      for (final user in users) {
        setState(user);
      }
    }

    // Do not request users from the server if we have already have a complete list locally.
    if (participantListComplete && !enforceFetchFromServer) {
      return getParticipants(membershipFilter);
    }

    cache ??= encrypted;

    final memberCount = summary.mJoinedMemberCount;
    if (!suppressWarning && cache && memberCount != null && memberCount > 100) {
      Logs().w('''
        Loading a list of $memberCount participants for the room $id.
        This may affect the performance. Please make sure to not unnecessary
        request so many participants or suppress this warning.
      ''');
    }

    final matrixEvents = await client.getMembersByRoom(id);
    final users =
        matrixEvents
            ?.map((e) => Event.fromMatrixEvent(e, this).asUser)
            .toList() ??
        [];

    if (cache) {
      for (final user in users) {
        setState(user); // at *least* cache this in-memory
        await client.database.storeEventUpdate(
          id,
          user,
          EventUpdateType.state,
          client,
        );
      }
    }

    users.removeWhere((u) => !membershipFilter.contains(u.membership));
    return users;
  }

  /// Checks if the local participant list of joined and invited users is complete.
  bool get participantListComplete {
    final joinedMemberCount = summary.mJoinedMemberCount;
    final invitedMemberCount = summary.mInvitedMemberCount;
    // We can not know if the participant list is complete!
    if (joinedMemberCount == null || invitedMemberCount == null) return false;

    final knownParticipants = getParticipants();
    final joinedCount = knownParticipants
        .where((u) => u.membership == Membership.join)
        .length;
    final invitedCount = knownParticipants
        .where((u) => u.membership == Membership.invite)
        .length;

    return joinedMemberCount == joinedCount &&
        invitedMemberCount == invitedCount;
  }

  @Deprecated(
    'The method was renamed unsafeGetUserFromMemoryOrFallback. Please prefer requestParticipants.',
  )
  User getUserByMXIDSync(String mxID) {
    return unsafeGetUserFromMemoryOrFallback(mxID);
  }

  /// Returns the [User] object for the given [mxID] or return
  /// a fallback [User] and start a request to get the user
  /// from the homeserver.
  User unsafeGetUserFromMemoryOrFallback(String mxID) {
    final user = getState(EventTypes.RoomMember, mxID);
    if (user != null) {
      return user.asUser(this);
    } else {
      if (mxID.isValidMatrixIdStrict()) {
        // ignore: discarded_futures
        requestUser(mxID, ignoreErrors: true);
      }
      return User(mxID, room: this);
    }
  }

  // Internal helper to implement requestUser
  Future<User?> _requestSingleParticipantViaState(
    String mxID, {
    required bool ignoreErrors,
  }) async {
    try {
      Logs().v('Request missing user $mxID in room $id from the server...');
      final resp = await client.getRoomStateWithKey(
        id,
        EventTypes.RoomMember,
        mxID,
      );

      // valid member events require a valid membership key
      final membership = resp.tryGet<String>('membership', TryGet.required);
      assert(membership != null);

      final foundUser = User(
        mxID,
        room: this,
        displayName: resp.tryGet<String>('displayname', TryGet.silent),
        avatarUrl: resp.tryGet<String>('avatar_url', TryGet.silent),
        membership: membership,
      );

      // Store user in database:
      await client.database.transaction(() async {
        await client.database.storeEventUpdate(
          id,
          foundUser,
          EventUpdateType.state,
          client,
        );
      });

      return foundUser;
    } on MatrixException catch (_) {
      // Ignore if we have no permission
      return null;
    } catch (e, s) {
      if (!ignoreErrors) {
        rethrow;
      } else {
        Logs().w('Unable to request the user $mxID from the server', e, s);
        return null;
      }
    }
  }

  // Internal helper to implement requestUser
  Future<User?> _requestUser(
    String mxID, {
    required bool ignoreErrors,
    required bool requestState,
    required bool requestProfile,
  }) async {
    // Is user already in cache?

    // If not in cache, try the database
    var foundUser = getState(EventTypes.RoomMember, mxID)?.asUser(this);

    // If the room is not postloaded, check the database
    if (partial && foundUser == null) {
      foundUser = await client.database.getUser(mxID, this);
    }

    // If not in the database, try fetching the member from the server
    if (requestState && foundUser == null) {
      foundUser = await _requestSingleParticipantViaState(
        mxID,
        ignoreErrors: ignoreErrors,
      );
    }

    // If the user isn't found or they have left and no displayname set anymore, request their profile from the server
    if (requestProfile) {
      if (foundUser
          case null ||
              User(
                membership: Membership.ban || Membership.leave,
                displayName: null,
              )) {
        try {
          final profile = await client.getUserProfile(mxID);
          foundUser = User(
            mxID,
            displayName: profile.displayname,
            avatarUrl: profile.avatarUrl?.toString(),
            membership: foundUser?.membership.name ?? Membership.leave.name,
            room: this,
          );
        } catch (e, s) {
          if (!ignoreErrors) {
            rethrow;
          } else {
            if (e is MatrixException && e.errcode == 'M_NOT_FOUND') {
              Logs().v(
                'Unable to request the profile $mxID from the server (user not found)',
                e,
              );
            } else {
              Logs().w(
                'Unable to request the profile $mxID from the server',
                e,
                s,
              );
            }
          }
        }
      }
    }

    if (foundUser == null) return null;
    // make sure we didn't actually store anything by the time we did those requests
    final userFromCurrentState = getState(
      EventTypes.RoomMember,
      mxID,
    )?.asUser(this);

    // Set user in the local state if the state changed.
    // If we set the state unconditionally, we might end up with a client calling this over and over thinking the user changed.
    if (userFromCurrentState == null ||
        userFromCurrentState.displayName != foundUser.displayName) {
      setState(foundUser);
      // ignore: deprecated_member_use_from_same_package
      onUpdate.add(id);
    }

    return foundUser;
  }

  final Map<
    ({String mxID, bool ignoreErrors, bool requestState, bool requestProfile}),
    AsyncCache<User?>
  >
  _inflightUserRequests = {};

  /// Requests a missing [User] for this room. Important for clients using
  /// lazy loading. If the user can't be found this method tries to fetch
  /// the displayname and avatar from the server if [requestState] is true.
  /// If that fails, it falls back to requesting the global profile if
  /// [requestProfile] is true.
  Future<User?> requestUser(
    String mxID, {
    bool ignoreErrors = false,
    bool requestState = true,
    bool requestProfile = true,
  }) async {
    assert(mxID.isValidMatrixIdStrict());

    final parameters = (
      mxID: mxID,
      ignoreErrors: ignoreErrors,
      requestState: requestState,
      requestProfile: requestProfile,
    );

    final cache = _inflightUserRequests[parameters] ??= AsyncCache.ephemeral();

    try {
      final user = await cache.fetch(
        () => _requestUser(
          mxID,
          ignoreErrors: ignoreErrors,
          requestState: requestState,
          requestProfile: requestProfile,
        ),
      );
      _inflightUserRequests.remove(parameters);
      return user;
    } catch (_) {
      _inflightUserRequests.remove(parameters);
      rethrow;
    }
  }

  /// Searches for the event in the local cache and then on the server if not
  /// found. Returns null if not found anywhere.
  Future<Event?> getEventById(String eventID) async {
    try {
      final dbEvent = await client.database.getEventById(eventID, this);
      if (dbEvent != null) return dbEvent;
      final matrixEvent = await client.getOneRoomEvent(id, eventID);
      final event = Event.fromMatrixEvent(matrixEvent, this);
      if (event.type == EventTypes.Encrypted && client.encryptionEnabled) {
        // attempt decryption
        return await client.encryption?.decryptRoomEvent(event);
      }
      return event;
    } on MatrixException catch (err) {
      if (err.errcode == 'M_NOT_FOUND') {
        return null;
      }
      rethrow;
    }
  }

  /// Returns the room version if specified in the `m.room.create` state event.
  String? get roomVersion =>
      getState(EventTypes.RoomCreate)?.content.tryGet<String>('room_version');

  /// Returns the creator's user ID of the room by fetching the sender of the
  /// `m.room.create` event.
  Set<String> get creatorUserIds {
    final creationEvent = getState(EventTypes.RoomCreate);
    if (creationEvent == null) return {};
    final additionalCreators =
        creationEvent.content.tryGetList<String>('additional_creators') ?? [];
    return {creationEvent.senderId, ...additionalCreators};
  }

  /// Returns the power level of the given user ID.
  /// If a user_id is in the users list, then that user_id has the associated
  /// power level. Otherwise they have the default level users_default.
  /// If users_default is not supplied, it is assumed to be 0. If the room
  /// contains no m.room.power_levels event, the room’s creator has a power
  /// level of 100, and all other users have a power level of 0.
  /// For room version 12 and above the room creator always has maximum
  /// power level.
  PowerLevel getPowerLevelByUserId(String userId) {
    // Room creator has maximum power level:
    if (creatorUserIds.contains(userId) &&
        !((int.tryParse(roomVersion ?? '') ?? 0) < 12)) {
      return PowerLevel.owner;
    }

    final powerLevelMap = getState(EventTypes.RoomPowerLevels)?.content;

    final userSpecificPowerLevel = powerLevelMap
        ?.tryGetMap<String, Object?>('users')
        ?.tryGet<int>(userId);

    final defaultUserPowerLevel = powerLevelMap?.tryGet<int>('users_default');

    final fallbackPowerLevel =
        getState(EventTypes.RoomCreate)?.senderId == userId
        ? PowerLevel.defaultAdminLevel
        : PowerLevel.defaultUserLevel;

    return PowerLevel(
      userSpecificPowerLevel ?? defaultUserPowerLevel ?? fallbackPowerLevel,
    );
  }

  /// Returns the user's own power level.
  PowerLevel get ownPowerLevel {
    final userId = client.userID;
    // This makes sure we don't run into null check exceptions if by any reason
    // the client of the room object doesn't have the userId
    if (userId == null) return PowerLevel.user;
    return getPowerLevelByUserId(userId);
  }

  /// Returns the power levels from all users for this room or null if not given.
  @Deprecated('Use `getPowerLevelByUserId(String userId)` instead')
  Map<String, int>? get powerLevels {
    final powerLevelState = getState(
      EventTypes.RoomPowerLevels,
    )?.content['users'];
    return (powerLevelState is Map<String, int>) ? powerLevelState : null;
  }

  /// Uploads a new avatar for this room. Returns the event ID of the new
  /// m.room.avatar event. Insert null to remove the current avatar.
  Future<String> setAvatar(MatrixFile? file) async {
    final uploadResp = file == null
        ? null
        : await client.uploadContent(file.bytes, filename: file.name);
    return await client.setRoomStateWithKey(id, EventTypes.RoomAvatar, '', {
      if (uploadResp != null) 'url': uploadResp.toString(),
    });
  }

  /// The level required to ban a user.
  bool get canBan {
    if (membership != Membership.join) return false;
    return (getState(EventTypes.RoomPowerLevels)?.content.tryGet<int>('ban') ??
            PowerLevel.defaultModeratorLevel) <=
        ownPowerLevel.level;
  }

  /// returns if user can change a particular state event by comparing `ownPowerLevel`
  /// with possible overrides in `events`, if not present compares `ownPowerLevel`
  /// with state_default
  bool canChangeStateEvent(String action) {
    if (membership != Membership.join) return false;
    return powerForChangingStateEvent(action) <= ownPowerLevel;
  }

  /// returns the powerlevel required for changing the `action` defaults to
  /// state_default if `action` isn't specified in events override.
  /// If there is no state_default in the m.room.power_levels event, the
  /// state_default is 50. If the room contains no m.room.power_levels event,
  /// the state_default is 0.
  PowerLevel powerForChangingStateEvent(String action) {
    final powerLevelMap = getState(EventTypes.RoomPowerLevels)?.content;
    if (powerLevelMap == null) return PowerLevel.user;
    return PowerLevel(
      powerLevelMap.tryGetMap<String, Object?>('events')?.tryGet<int>(action) ??
          powerLevelMap.tryGet<int>('state_default') ??
          PowerLevel.defaultModeratorLevel,
    );
  }

  /// if returned value is not null `EventTypes.GroupCallMember` is present
  /// and group calls can be used
  bool get groupCallsEnabledForEveryone {
    final powerLevelMap = getState(EventTypes.RoomPowerLevels)?.content;
    if (powerLevelMap == null) return false;
    return powerForChangingStateEvent(EventTypes.GroupCallMember) <=
        getDefaultPowerLevel(powerLevelMap);
  }

  bool get canJoinGroupCall => canChangeStateEvent(EventTypes.GroupCallMember);

  /// sets the `EventTypes.GroupCallMember` power level to users default for
  /// group calls, needs permissions to change power levels
  Future<void> enableGroupCalls() async {
    if (!canChangePowerLevel) return;
    final currentPowerLevelsMap = getState(EventTypes.RoomPowerLevels)?.content;
    if (currentPowerLevelsMap != null) {
      final newPowerLevelMap = currentPowerLevelsMap;
      final eventsMap =
          newPowerLevelMap.tryGetMap<String, Object?>('events') ??
          <String, Object?>{};
      eventsMap.addAll({
        EventTypes.GroupCallMember: getDefaultPowerLevel(currentPowerLevelsMap),
      });
      newPowerLevelMap.addAll({'events': eventsMap});
      await client.setRoomStateWithKey(
        id,
        EventTypes.RoomPowerLevels,
        '',
        newPowerLevelMap,
      );
    }
  }

  /// Takes in `[m.room.power_levels].content` and returns the default power level
  PowerLevel getDefaultPowerLevel(Map<String, dynamic> powerLevelMap) {
    return PowerLevel(powerLevelMap.tryGet('users_default') ?? 0);
  }

  /// The default level required to send message events. This checks if the
  /// user is capable of sending `m.room.message` events.
  /// Please be aware that this also returns false
  /// if the room is encrypted but the client is not able to use encryption.
  /// If you do not want this check or want to check other events like
  /// `m.sticker` use `canSendEvent('<event-type>')`.
  bool get canSendDefaultMessages {
    if (encrypted && !client.encryptionEnabled) return false;
    if (isExtinct) return false;
    if (membership != Membership.join) return false;

    return canSendEvent(encrypted ? EventTypes.Encrypted : EventTypes.Message);
  }

  /// The level required to invite a user.
  bool get canInvite {
    if (membership != Membership.join) return false;
    return PowerLevel(
          getState(EventTypes.RoomPowerLevels)?.content.tryGet<int>('invite') ??
              PowerLevel.defaultUserLevel,
        ) <=
        ownPowerLevel;
  }

  /// The level required to kick a user.
  bool get canKick {
    if (membership != Membership.join) return false;
    return PowerLevel(
          getState(EventTypes.RoomPowerLevels)?.content.tryGet<int>('kick') ??
              PowerLevel.defaultModeratorLevel,
        ) <=
        ownPowerLevel;
  }

  /// The level required to redact an event.
  bool get canRedact {
    if (membership != Membership.join) return false;
    return PowerLevel(
          getState(EventTypes.RoomPowerLevels)?.content.tryGet<int>('redact') ??
              PowerLevel.defaultModeratorLevel,
        ) <=
        ownPowerLevel;
  }

  ///  	The default level required to send state events. Can be overridden by the events key.
  bool get canSendDefaultStates {
    final powerLevelsMap = getState(EventTypes.RoomPowerLevels)?.content;
    if (powerLevelsMap == null) return PowerLevel.user <= ownPowerLevel;
    return PowerLevel(
          getState(
                EventTypes.RoomPowerLevels,
              )?.content.tryGet<int>('state_default') ??
              PowerLevel.defaultModeratorLevel,
        ) <=
        ownPowerLevel;
  }

  bool get canChangePowerLevel =>
      canChangeStateEvent(EventTypes.RoomPowerLevels);

  /// The level required to send a certain event. Defaults to 0 if there is no
  /// events_default set or there is no power level state in the room.
  bool canSendEvent(String eventType) {
    if (membership != Membership.join) return false;
    final powerLevelsMap = getState(EventTypes.RoomPowerLevels)?.content;

    final pl = PowerLevel(
      powerLevelsMap
              ?.tryGetMap<String, Object?>('events')
              ?.tryGet<int>(eventType) ??
          powerLevelsMap?.tryGet<int>('events_default') ??
          0,
    );

    return ownPowerLevel >= pl;
  }

  /// The power level requirements for specific notification types.
  bool canSendNotification(String userid, {String notificationType = 'room'}) {
    final userLevel = getPowerLevelByUserId(userid);
    final notificationLevel = PowerLevel(
      getState(EventTypes.RoomPowerLevels)?.content
              .tryGetMap<String, Object?>('notifications')
              ?.tryGet<int>(notificationType) ??
          PowerLevel.defaultModeratorLevel,
    );

    return userLevel >= notificationLevel;
  }

  /// Returns the [PushRuleState] for this room, based on the m.push_rules stored in
  /// the account_data.
  PushRuleState get pushRuleState {
    final globalPushRules = client.globalPushRules;
    if (globalPushRules == null) {
      // We have no push rules specified at all so we fallback to just notify:
      return PushRuleState.notify;
    }

    final overridePushRules = globalPushRules.override;
    if (overridePushRules != null) {
      for (final pushRule in overridePushRules) {
        if (pushRule.ruleId == id) {
          // "dont_notify" and "coalesce" should be ignored in actions since
          // https://spec.matrix.org/v1.7/client-server-api/#actions
          pushRule.actions
            ..remove('dont_notify')
            ..remove('coalesce');
          if (pushRule.actions.isEmpty) {
            return PushRuleState.dontNotify;
          }
          break;
        }
      }
    }

    final roomPushRules = globalPushRules.room;
    if (roomPushRules != null) {
      for (final pushRule in roomPushRules) {
        if (pushRule.ruleId == id) {
          // "dont_notify" and "coalesce" should be ignored in actions since
          // https://spec.matrix.org/v1.7/client-server-api/#actions
          pushRule.actions
            ..remove('dont_notify')
            ..remove('coalesce');
          if (pushRule.actions.isEmpty) {
            return PushRuleState.mentionsOnly;
          }
          break;
        }
      }
    }

    return PushRuleState.notify;
  }

  /// Sends a request to the homeserver to set the [PushRuleState] for this room.
  /// Returns ErrorResponse if something goes wrong.
  Future<void> setPushRuleState(PushRuleState newState) async {
    if (newState == pushRuleState) return;
    dynamic resp;
    switch (newState) {
      // All push notifications should be sent to the user
      case PushRuleState.notify:
        if (pushRuleState == PushRuleState.dontNotify) {
          await client.deletePushRule(PushRuleKind.override, id);
        } else if (pushRuleState == PushRuleState.mentionsOnly) {
          await client.deletePushRule(PushRuleKind.room, id);
        }
        break;
      // Only when someone mentions the user, a push notification should be sent
      case PushRuleState.mentionsOnly:
        if (pushRuleState == PushRuleState.dontNotify) {
          await client.deletePushRule(PushRuleKind.override, id);
          await client.setPushRule(PushRuleKind.room, id, []);
        } else if (pushRuleState == PushRuleState.notify) {
          await client.setPushRule(PushRuleKind.room, id, []);
        }
        break;
      // No push notification should be ever sent for this room.
      case PushRuleState.dontNotify:
        if (pushRuleState == PushRuleState.mentionsOnly) {
          await client.deletePushRule(PushRuleKind.room, id);
        }
        await client.setPushRule(
          PushRuleKind.override,
          id,
          [],
          conditions: [
            PushCondition(
              kind: PushRuleConditions.eventMatch.name,
              key: 'room_id',
              pattern: id,
            ),
          ],
        );
    }
    return resp;
  }

  /// Redacts this event. Throws `ErrorResponse` on error.
  Future<String?> redactEvent(
    String eventId, {
    String? reason,
    String? txid,

    /// If true the client checks the `/versions` endpoint if the server
    /// supports MSC3912 for relation based redaction. Otherwise the client
    /// fetches all edits and redacts them in a loop by themself, while it
    /// auto resolves rate limits, which can take some time.
    bool redactAllEdits = false,
  }) async {
    // Create new transaction id
    String messageID;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (txid == null) {
      messageID = 'msg$now';
    } else {
      messageID = txid;
    }
    final data = <String, dynamic>{};
    if (reason != null) data['reason'] = reason;

    if (!redactAllEdits) {
      return await client.redactEvent(id, eventId, messageID, reason: reason);
    }

    final versions = await client.getVersions();
    if (versions.unstableFeatures?['org.matrix.msc3912'] == true) {
      return await client.redactEventWithRelTypes(
        id,
        eventId,
        messageID,
        reason: reason,
        withRelTypes: ['m.replace'],
      );
    }

    final edits = await client.getRelatingEventsWithRelType(
      id,
      eventId,
      RelationshipTypes.edit,
    );
    for (final edit in edits.chunk) {
      final txnid = client.generateUniqueTransactionId();
      try {
        await client.redactEvent(id, edit.eventId, txnid, reason: reason);
      } on MatrixException catch (e) {
        final retryAfterMs = e.retryAfterMs;
        if (retryAfterMs == null) rethrow;
        await Future.delayed(Duration(milliseconds: retryAfterMs));
        await client.redactEvent(id, edit.eventId, txnid, reason: reason);
      }
    }

    return await client.redactEvent(id, eventId, messageID, reason: reason);
  }

  /// This tells the server that the user is typing for the next N milliseconds
  /// where N is the value specified in the timeout key. Alternatively, if typing is false,
  /// it tells the server that the user has stopped typing.
  Future<void> setTyping(bool isTyping, {int? timeout}) =>
      client.setTyping(client.userID!, id, isTyping, timeout: timeout);

  /// A room may be public meaning anyone can join the room without any prior action. Alternatively,
  /// it can be invite meaning that a user who wishes to join the room must first receive an invite
  /// to the room from someone already inside of the room. Currently, knock and private are reserved
  /// keywords which are not implemented.
  JoinRules? get joinRules {
    final joinRulesString = getState(
      EventTypes.RoomJoinRules,
    )?.content.tryGet<String>('join_rule');
    return JoinRules.values.singleWhereOrNull(
      (element) => element.text == joinRulesString,
    );
  }

  /// Changes the join rules. You should check first if the user is able to change it.
  Future<void> setJoinRules(
    JoinRules joinRules, {

    /// For restricted rooms, the id of the room where a user needs to be member.
    /// Learn more at https://spec.matrix.org/latest/client-server-api/#restricted-rooms
    List<String>? allowConditionRoomIds,
    @Deprecated('Use allowConditionRoomIds instead!')
    String? allowConditionRoomId,
  }) async {
    if (allowConditionRoomId != null) {
      allowConditionRoomIds ??= [];
      allowConditionRoomIds.add(allowConditionRoomId);
    }

    await client.setRoomStateWithKey(id, EventTypes.RoomJoinRules, '', {
      'join_rule': joinRules.text,
      if (allowConditionRoomIds != null && allowConditionRoomIds.isNotEmpty)
        'allow': allowConditionRoomIds
            .map(
              (allowConditionRoomId) => {
                'room_id': allowConditionRoomId,
                'type': 'm.room_membership',
              },
            )
            .toList(),
    });
    return;
  }

  /// Whether the user has the permission to change the join rules.
  bool get canChangeJoinRules => canChangeStateEvent(EventTypes.RoomJoinRules);

  /// This event controls whether guest users are allowed to join rooms. If this event
  /// is absent, servers should act as if it is present and has the guest_access value "forbidden".
  GuestAccess get guestAccess {
    final guestAccessString = getState(
      EventTypes.GuestAccess,
    )?.content.tryGet<String>('guest_access');
    return GuestAccess.values.singleWhereOrNull(
          (element) => element.text == guestAccessString,
        ) ??
        GuestAccess.forbidden;
  }

  /// Changes the guest access. You should check first if the user is able to change it.
  Future<void> setGuestAccess(GuestAccess guestAccess) async {
    await client.setRoomStateWithKey(id, EventTypes.GuestAccess, '', {
      'guest_access': guestAccess.text,
    });
    return;
  }

  /// Whether the user has the permission to change the guest access.
  bool get canChangeGuestAccess => canChangeStateEvent(EventTypes.GuestAccess);

  /// This event controls whether a user can see the events that happened in a room from before they joined.
  HistoryVisibility? get historyVisibility {
    final historyVisibilityString = getState(
      EventTypes.HistoryVisibility,
    )?.content.tryGet<String>('history_visibility');
    return HistoryVisibility.values.singleWhereOrNull(
      (element) => element.text == historyVisibilityString,
    );
  }

  /// Changes the history visibility. You should check first if the user is able to change it.
  Future<void> setHistoryVisibility(HistoryVisibility historyVisibility) async {
    await client.setRoomStateWithKey(id, EventTypes.HistoryVisibility, '', {
      'history_visibility': historyVisibility.text,
    });
    return;
  }

  /// Whether the user has the permission to change the history visibility.
  bool get canChangeHistoryVisibility =>
      canChangeStateEvent(EventTypes.HistoryVisibility);

  /// Returns the encryption algorithm. Currently only `m.megolm.v1.aes-sha2` is supported.
  /// Returns null if there is no encryption algorithm.
  String? get encryptionAlgorithm =>
      getState(EventTypes.Encryption)?.parsedRoomEncryptionContent.algorithm;

  /// Checks if this room is encrypted.
  bool get encrypted => encryptionAlgorithm != null;

  Future<void> enableEncryption({int algorithmIndex = 0}) async {
    if (encrypted) throw ('Encryption is already enabled!');
    final algorithm = Client.supportedGroupEncryptionAlgorithms[algorithmIndex];
    await client.setRoomStateWithKey(id, EventTypes.Encryption, '', {
      'algorithm': algorithm,
    });
    return;
  }

  /// Returns all known device keys for all participants in this room.
  Future<List<DeviceKeys>> getUserDeviceKeys() async {
    await client.userDeviceKeysLoading;
    final deviceKeys = <DeviceKeys>[];

    final users = await requestParticipants(
      const [Membership.join, Membership.invite, Membership.knock],
      true,
      true,
      // If this is our first megolm session we want to refetch all members
      // from the server
      client.encryption?.keyManager.getOutboundGroupSession(id) == null,
    );
    users.removeWhere(
      (user) => ![Membership.invite, Membership.join].contains(user.membership),
    );

    // Safety net: if we have participants we have never fetched the device
    // keys of (e.g. their membership event came down while the room was only
    // partially loaded or got lost in a gappy sync), fetch them now instead
    // of silently encrypting without them, as they would otherwise never be
    // able to decrypt any message in this room.
    final missingUserIds = users
        .map((user) => user.id)
        .where((userId) => client.userDeviceKeys[userId] == null)
        .toSet();
    if (missingUserIds.isNotEmpty) {
      Logs().i(
        '[E2EE] Fetching device keys of ${missingUserIds.length} untracked users in $id before encrypting',
      );
      await client.updateUserDeviceKeys(additionalUsers: missingUserIds);
    }

    for (final user in users) {
      final userDeviceKeys = client.userDeviceKeys[user.id]?.deviceKeys.values;
      if (userDeviceKeys != null) {
        deviceKeys.addAll(userDeviceKeys);
      }
    }
    return deviceKeys;
  }

  Future<void> requestSessionKey(String sessionId, String senderKey) async {
    if (!client.encryptionEnabled) {
      return;
    }
    await client.encryption?.keyManager.request(this, sessionId, senderKey);
  }

  Future<void> _handleFakeSync(
    SyncUpdate syncUpdate, {
    Direction? direction,
  }) async {
    await client.database.transaction(() async {
      await client.handleSync(syncUpdate, direction: direction);
    });
  }

  /// Whether this is an extinct room which has been archived in favor of a new
  /// room which replaces this. Use `getLegacyRoomInformations()` to get more
  /// informations about it if this is true.
  bool get isExtinct => getState(EventTypes.RoomTombstone) != null;

  /// Returns informations about how this room is
  TombstoneContent? get extinctInformations =>
      getState(EventTypes.RoomTombstone)?.parsedTombstoneContent;

  /// Checks if the `m.room.create` state has a `type` key with the value
  /// `m.space`.
  bool get isSpace =>
      getState(EventTypes.RoomCreate)?.content.tryGet<String>('type') ==
      RoomCreationTypes.mSpace;

  /// The parents of this room. Currently this SDK doesn't yet set the canonical
  /// flag and is not checking if this room is in fact a child of this space.
  /// You should therefore not rely on this and always check the children of
  /// the space.
  List<SpaceParent> get spaceParents =>
      states[EventTypes.SpaceParent]?.values
          .map(SpaceParent.fromState)
          .where((child) => child.via.isNotEmpty)
          .toList() ??
      [];

  /// List all children of this space. Children without a `via` domain will be
  /// ignored.
  /// Children are sorted by the `order` while those without this field will be
  /// sorted at the end of the list.
  List<SpaceChild> get spaceChildren =>
      !isSpace
            ? throw Exception('Room is not a space!')
            : (states[EventTypes.SpaceChild]?.values
                      .map(SpaceChild.fromState)
                      .where((child) => child.via.isNotEmpty)
                      .toList() ??
                  [])
        ..sort(
          (a, b) => a.order.isEmpty || b.order.isEmpty
              ? b.order.compareTo(a.order)
              : a.order.compareTo(b.order),
        );

  /// Adds or edits a child of this space.
  Future<void> setSpaceChild(
    String roomId, {
    List<String>? via,
    String? order,
    bool? suggested,
  }) async {
    if (!isSpace) throw Exception('Room is not a space!');
    via ??= [client.userID!.domain!];
    await client.setRoomStateWithKey(id, EventTypes.SpaceChild, roomId, {
      'via': via,
      'order': ?order,
      'suggested': ?suggested,
    });
    await client.setRoomStateWithKey(roomId, EventTypes.SpaceParent, id, {
      'via': via,
    });
    return;
  }

  /// Generates a matrix.to link with appropriate routing info to share the room
  Future<Uri> matrixToInviteLink() async {
    if (canonicalAlias.isNotEmpty) {
      return Uri.parse(
        'https://matrix.to/#/${Uri.encodeComponent(canonicalAlias)}',
      );
    }
    final queryParameters = [];
    final users = await requestParticipants([Membership.join]);
    final currentPowerLevelsMap = getState(EventTypes.RoomPowerLevels)?.content;

    final temp = List<User>.from(users);
    temp.removeWhere((user) => user.powerLevel < PowerLevel.moderator);
    if (currentPowerLevelsMap != null) {
      // just for weird rooms
      temp.removeWhere(
        (user) => user.powerLevel < getDefaultPowerLevel(currentPowerLevelsMap),
      );
    }

    if (temp.isNotEmpty) {
      temp.sort((a, b) => a.powerLevel.level.compareTo(b.powerLevel.level));
      if (temp.last.id.domain != null) {
        queryParameters.add(temp.last.id.domain);
      }
    }

    final servers = <String, int>{};
    for (final user in users) {
      if (user.id.domain != null) {
        if (servers.containsKey(user.id.domain)) {
          servers[user.id.domain!] = servers[user.id.domain!]! + 1;
        } else {
          servers[user.id.domain!] = 1;
        }
      }
    }
    final sortedServers = Map.fromEntries(
      servers.entries.toList()..sort((e1, e2) => e2.value.compareTo(e1.value)),
    ).keys.take(3);
    for (final server in sortedServers) {
      if (!queryParameters.contains(server)) {
        queryParameters.add(server);
      }
    }

    var queryString = '?';
    for (var i = 0; i < min(queryParameters.length, 3); i++) {
      if (i != 0) {
        queryString += '&';
      }
      queryString += 'via=${queryParameters[i]}';
    }
    return Uri.parse(
      'https://matrix.to/#/${Uri.encodeComponent(id)}$queryString',
    );
  }

  /// Remove a child from this space by removing the space child and optionally
  /// space parent state events.
  Future<void> removeSpaceChild(String roomId) async {
    if (!isSpace) throw Exception('Room is not a space!');

    await client.setRoomStateWithKey(id, EventTypes.SpaceChild, roomId, {});

    // Optionally remove the space parent state event in the former space child.
    if (client
            .getRoomById(roomId)
            ?.canChangeStateEvent(EventTypes.SpaceParent) ==
        true) {
      await client.setRoomStateWithKey(roomId, EventTypes.SpaceParent, id, {});
    }
  }

  /// Performs a search for `searchTerm` or a more complex `searchFunc()`.
  /// Be aware that the entire room history (limited by `limit`) will be
  /// downloaded, decrypted and then checked which needs a lot of time. If
  /// there are events left in the timeline you get a `nextBatch` back which
  /// you can use for the next iteration.
  Future<({List<Event> events, String? nextBatch, DateTime? searchedUntil})>
  searchEvents({
    String? searchTerm,
    bool Function(Event)? searchFunc,
    String? nextBatch,

    /// The amount of events requested from the server in one call. Also used
    /// to chunk database requests.
    int limit = 1000,

    /// Other event types are not requested from the server.
    Set<String> includeEventTypes = const {
      EventTypes.Message,
      EventTypes.Encrypted,
    },
  }) async {
    assert(searchTerm != null || searchFunc != null);

    searchFunc ??= (event) =>
        event.body.toLowerCase().contains(searchTerm!.toLowerCase());
    final foundEvents = <Event>[];

    // We first check out what we have in database:
    if (nextBatch == null) {
      List<Event> databaseEvents;
      var start = 0;
      var timelineComplete = false;
      do {
        databaseEvents = await client.database.getEventList(
          this,
          start: start,
          limit: limit,
        );
        start += limit;
        foundEvents.addAll(databaseEvents.where(searchFunc));
        if (databaseEvents.lastOrNull?.type == EventTypes.RoomCreate) {
          timelineComplete = true;
          break;
        }
      } while (databaseEvents.isNotEmpty);

      if (timelineComplete) {
        // We have the complete timeline locally, so we stop here:
        return (
          events: foundEvents,
          nextBatch: null,
          searchedUntil: databaseEvents.lastOrNull?.originServerTs,
        );
      }
    }

    final filter = StateFilter(types: includeEventTypes.toList());
    nextBatch ??= prev_batch;
    // Request `limit` events from server, decrypt and filter them and return.
    final historyResult = await client.getRoomEvents(
      id,
      Direction.b,
      from: nextBatch ?? prev_batch,
      limit: limit,
      filter: jsonEncode(filter.toJson()),
    );
    final events = historyResult.chunk
        .map((matrixEvent) => Event.fromMatrixEvent(matrixEvent, this))
        .toList();

    /// Attempt decrypting the event, if it fails, load the key and try again once.
    /// Returns null if event cannot be decrypted.
    Future<Event?> loadKeysAndDecryptEvent(
      Event event, {
      bool keyAlreadyLoaded = false,
    }) async {
      final decrypted = await client.encryption!.decryptRoomEvent(
        event,
        store: false,
        updateType: EventUpdateType.history,
      );
      if (decrypted.type != EventTypes.Encrypted) {
        return decrypted;
      } else if (!keyAlreadyLoaded) {
        final content = event.parsedRoomEncryptedContent;
        if (content.sessionId != null) {
          await client.encryption!.keyManager.maybeAutoRequest(
            id,
            content.sessionId!,
            content.senderKey,
            tryOnlineBackup: true,
            onlineKeyBackupOnly: true,
            awaitRequest: true,
          );
          return loadKeysAndDecryptEvent(event, keyAlreadyLoaded: true);
        }
      }
      return null;
    }

    // Decrypt all events one after another:
    for (final (index, event) in events.indexed) {
      if (event.type == EventTypes.Encrypted && client.encryption != null) {
        final decrypted = await loadKeysAndDecryptEvent(event);
        if (decrypted != null) {
          events[index] = decrypted;
        }
      }
    }
    events.removeWhere((event) => event.type == EventTypes.Encrypted);
    foundEvents.addAll(events.where(searchFunc));
    return (
      events: foundEvents,
      nextBatch: historyResult.end,
      searchedUntil: historyResult.chunk.lastOrNull?.originServerTs,
    );
  }

  @override
  bool operator ==(Object other) => (other is Room && other.id == id);

  @override
  int get hashCode => Object.hashAll([id]);
}

enum EncryptionHealthState { allVerified, unverifiedDevices }

/// Agent-Ecosystem (03.12.2026): Der Raum ist verschlüsselt, die Verschlüsselung
/// des Clients ist aber (noch) nicht bereit. Eine Datei wird dann NICHT gesendet —
/// lieber ein sichtbarer Fehler als ein Klartext-Upload in einen verschlüsselten
/// Raum. Siehe [Room.dateiVerschluesselungErzwingen].
class DateiVerschluesselungNichtBereit extends VerschluesselungNichtBereit {
  const DateiVerschluesselungNichtBereit(super.roomId);

  @override
  String toString() =>
      'DateiVerschluesselungNichtBereit: Raum $roomId ist verschlüsselt, die '
      'Verschlüsselung ist nicht bereit — Datei nicht gesendet.';
}

/// Agent-Ecosystem (03.12.2026): Der Raum ist verschlüsselt, die Verschlüsselung
/// des Clients ist aber (noch) nicht bereit. Es wird NICHTS gesendet — weder
/// Nachricht noch Datei gehen im Klartext in einen verschlüsselten Raum.
/// [Room.sendEvent] markiert die Nachricht als fehlgeschlagen und gibt `null`
/// zurück; die Datei-Wege werfen [DateiVerschluesselungNichtBereit].
class VerschluesselungNichtBereit implements Exception {
  final String roomId;
  const VerschluesselungNichtBereit(this.roomId);

  @override
  String toString() =>
      'VerschluesselungNichtBereit: Raum $roomId ist verschlüsselt, die '
      'Verschlüsselung ist nicht bereit — nichts gesendet.';
}
