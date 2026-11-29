package com.meetdesk.mobile;

import com.github.luben.zstd.ZstdInputStream;
import com.google.protobuf.ByteString;

import java.io.*;

final class ToolData {
    static byte[] decode(ByteString data, boolean compressed) throws IOException {
        final int limit = 4 * 1024 * 1024;
        if (!compressed) {
            if (data.size() > limit) throw new IOException("数据块过大");
            return data.toByteArray();
        }
        try (InputStream in = new ZstdInputStream(data.newInput());
                ByteArrayOutputStream out = new ByteArrayOutputStream()) {
            byte[] buf = new byte[8192];
            int n;
            while ((n = in.read(buf)) != -1) {
                if (out.size() > limit - n) throw new IOException("解压数据过大");
                out.write(buf, 0, n);
            }
            return out.toByteArray();
        }
    }
}
