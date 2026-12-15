package com.meetdesk.mobile;

import org.xmlpull.v1.XmlPullParser;
import org.xmlpull.v1.XmlPullParserException;

import java.io.IOException;
import java.util.HashMap;
import java.util.Map;

/** Flat server fields and the Desktop entry from a legacy Sunshine application list. */
final class SunshineResponse {
    final Map<String, String> fields = new HashMap<>();
    int desktopId;

    static SunshineResponse parse(XmlPullParser xml) throws IOException, XmlPullParserException {
        SunshineResponse response = new SunshineResponse();
        boolean success = false;
        Map<String, String> app = null;
        StringBuilder value = new StringBuilder();
        int chars = 0;
        for (int event = xml.next(); event != XmlPullParser.END_DOCUMENT; event = xml.next()) {
            int depth = xml.getDepth();
            String name = xml.getName();
            if (event == XmlPullParser.START_TAG) {
                value.setLength(0);
                if (depth == 1) {
                    success = "root".equals(name) && "200".equals(xml.getAttributeValue(null, "status_code"));
                } else if (depth == 2 && "App".equals(name)) {
                    app = new HashMap<>();
                }
            } else if (event == XmlPullParser.TEXT) {
                String text = xml.getText();
                chars += text.length();
                if (chars > 262144) throw new IOException("串流响应过大");
                value.append(text);
            } else if (event == XmlPullParser.END_TAG) {
                if (depth == 3 && app != null) app.put(name, value.toString());
                if (depth == 2 && app == null) response.fields.put(name, value.toString());
                value.setLength(0);
                if (depth != 2 || app == null) continue;
                // Never pair a title with an ID from a different application.
                if (response.desktopId == 0 && "Desktop".equals(app.get("AppTitle"))) {
                    try {
                        int id = Integer.parseInt(app.get("ID"));
                        if (id > 0) response.desktopId = id;
                    } catch (NumberFormatException ignored) {
                        // Ignore incomplete entries and keep looking.
                    }
                }
                app = null;
            }
        }
        if (!success) throw new IOException("串流主机拒绝请求");
        return response;
    }
}
