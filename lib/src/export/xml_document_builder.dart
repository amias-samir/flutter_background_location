import 'package:xml/xml.dart';

/// Writes KML and GPX. Internal.
///
/// xml 7.4 renames it to `XmlNodeBuilder`, but needs Dart 3.14 for that. The
/// oldest supported Flutter gets a version that only has the old name.
// ignore: deprecated_member_use
typedef XmlDocumentBuilder = XmlBuilder;
