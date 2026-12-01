import 'dart:io';

import 'package:http/http.dart' as http;

/// The text of a request that failed before the server answered, for
/// `AdtoError.message`, without the request's URL or the ids it sent.
/// package:http ends its text with `uri=<the URL>`, whose query can carry
/// the device id, a redirect's `Location` can keep that query, and apps
/// send the message on to their crash reporters. The words
/// `installFailureReason` reads ("SocketException", "Failed host lookup",
/// "ClientException", …) stay.
String transportErrorText(Object error, Uri url) {
  String text;
  if (error is SocketException) {
    // package:http throws a ClientException that is also this
    // SocketException; rebuilt from its parts, its URL is left out.
    text =
        SocketException(
          error.message,
          osError: error.osError,
          address: error.address,
          port: error.port,
        ).toString();
  } else if (error is http.ClientException) {
    text = 'ClientException: ${error.message}';
  } else if (error is FormatException) {
    // Its source is the text that failed to parse, such as a redirect's
    // malformed Location, query and all.
    text = 'FormatException: ${error.message}';
  } else {
    text = '$error';
  }
  // Whatever else names the request keeps its path, not its query.
  text = text.replaceAll('$url', url.path);
  // And no id the request sent shows up anywhere, such as in the URL of a
  // redirect that kept the query. Short values (a page size) are no ids.
  for (final value in url.queryParameters.values) {
    if (value.length < _shortestId) continue;
    text = text
        .replaceAll(value, '…')
        .replaceAll(Uri.encodeQueryComponent(value), '…');
  }
  return text;
}

/// The shortest query value treated as an id: an Android device id has 16
/// characters, an install id or a UUID 36.
const _shortestId = 8;
