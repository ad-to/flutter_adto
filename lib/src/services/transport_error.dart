import 'dart:io';

import 'package:http/http.dart' as http;

/// The text of a request that failed before the server answered, for
/// `AdtoError.message`, without the request's URL. package:http ends its
/// text with `uri=<the URL>`, whose query can carry the device id, and apps
/// send the message on to their crash reporters. The words
/// `installFailureReason` reads ("SocketException", "Failed host lookup",
/// "ClientException", …) stay.
String transportErrorText(Object error, Uri url) {
  final String text;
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
  } else {
    text = '$error';
  }
  // Whatever else names the request keeps its path, not its query.
  return text.replaceAll('$url', url.path);
}
