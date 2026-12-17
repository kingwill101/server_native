part of 'bridge_runtime.dart';

/// Current bridge wire protocol version.
const int bridgeFrameProtocolVersion = 1;

const int _bridgeRequestChunkFrameType = 4;
const int _bridgeRequestEndFrameType = 5;
const int _bridgeResponseChunkFrameType = 7;
const int _bridgeResponseEndFrameType = 8;
const int _bridgeTunnelChunkFrameType = 9;
const int _bridgeTunnelCloseFrameType = 10;
const int _bridgeRequestFrameTypeTokenized = 11;
const int _bridgeResponseFrameTypeTokenized = 12;
const int _bridgeRequestStartFrameTypeTokenized = 13;
const int _bridgeResponseStartFrameTypeTokenized = 14;

/// Token marker indicating a literal (non-tokenized) header name follows.
const int _bridgeHeaderNameLiteralToken = 0xffff;
const Utf8Decoder _strictUtf8Decoder = Utf8Decoder(allowMalformed: false);

/// Header name table used by tokenized header encoding.
const List<String> _bridgeHeaderNameTable = <String>[
  'host',
  'connection',
  'user-agent',
  'accept',
  'accept-encoding',
  'accept-language',
  'content-type',
  'content-length',
  'transfer-encoding',
  'cookie',
  'set-cookie',
  'cache-control',
  'pragma',
  'upgrade',
  'authorization',
  'origin',
  'referer',
  'location',
  'server',
  'date',
  'x-forwarded-for',
  'x-forwarded-proto',
  'x-forwarded-host',
  'x-forwarded-port',
  'x-request-id',
  'sec-websocket-key',
  'sec-websocket-version',
  'sec-websocket-protocol',
  'sec-websocket-extensions',
];
