package com.meetdesk.mobile;

import org.junit.Test;
import org.kxml2.io.KXmlParser;
import java.io.IOException;
import java.io.StringReader;
import static org.junit.Assert.*;

public class SunshineResponseTest {
    private SunshineResponse parse(String body) throws Exception {
        KXmlParser parser = new KXmlParser();
        parser.setInput(new StringReader(body));
        return SunshineResponse.parse(parser);
    }

    @Test public void desktopAnywhereInList() throws Exception {
        String other = "<App><AppTitle>Editor</AppTitle><ID>91</ID></App>";
        String desktop = "<App><ID>42</ID><IsHdrSupported>1</IsHdrSupported><AppTitle>Desk&#116;op</AppTitle></App>";
        for (String body : new String[]{desktop + other, other + desktop, other + desktop + other,
                desktop + "<App><AppTitle>Desktop</AppTitle><ID>55</ID></App>"}) {
            assertEquals(42, parse("<root status_code='200'>" + body + "</root>").desktopId);
        }
    }

    @Test public void unrelatedEntriesAndServerFieldsStaySeparate() throws Exception {
        SunshineResponse response = parse("<root status_code='200'><meetdeskDesktopAppId>17</meetdeskDesktopAppId>"
                + "<App><ID>7</ID><meetdeskDesktopAppId>1</meetdeskDesktopAppId></App>"
                + "<App><AppTitle>Desktop</AppTitle></App>"
                + "<App><AppTitle>Desktop</AppTitle><ID>-4</ID></App>"
                + "<App><AppTitle>Desktop</AppTitle><ID>2147483648</ID></App>"
                + "<App><AppTitle>Desktop Tools</AppTitle><ID>74</ID></App>"
                + "<sessionUrl0>rtsp://127.0.0.1:44021</sessionUrl0></root>");
        assertEquals(0, response.desktopId);
        assertEquals(2, response.fields.size());
        assertEquals("17", response.fields.get("meetdeskDesktopAppId"));
        assertEquals("rtsp://127.0.0.1:44021", response.fields.get("sessionUrl0"));
    }

    @Test public void rejectsHostErrorAndOversizedResponse() {
        assertThrows(IOException.class, () -> parse("<root status_code='403'/>"));
        assertThrows(IOException.class, () -> parse("<other status_code='200'/>"));
        assertThrows(IOException.class, () -> parse("<root status_code='200'><name>"
                + "a".repeat(262145) + "</name></root>"));
    }
}
