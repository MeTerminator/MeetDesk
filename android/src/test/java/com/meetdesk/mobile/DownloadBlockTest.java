package com.meetdesk.mobile;

import static org.junit.Assert.*;

import com.google.protobuf.ByteString;
import hbb.MessageOuterClass.FileTransferBlock;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import org.junit.Test;

public class DownloadBlockTest {
    @Test public void badBlocksDoNotAppendToPartialDownload() throws IOException {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        FileTransferBlock block = FileTransferBlock.newBuilder()
                .setData(ByteString.copyFromUtf8("abc")).build();
        assertEquals(3, FilesTool.writeDownloadBlock(out, block, 6, 0));
        assertEquals("文件序号无效", assertThrows(IOException.class, () ->
                FilesTool.writeDownloadBlock(out, block.toBuilder().setFileNum(1).build(), 6, 3)).getMessage());
        assertEquals("远端文件已改变", assertThrows(IOException.class, () ->
                FilesTool.writeDownloadBlock(out, block, 5, 3)).getMessage());
        assertThrows(IOException.class, () -> FilesTool.writeDownloadBlock(
                out, FileTransferBlock.getDefaultInstance(), 2, 3));
        assertEquals("abc", out.toString("UTF-8"));
        assertEquals(3, FilesTool.writeDownloadBlock(out, block, 6, 3));
        assertEquals("abcabc", out.toString("UTF-8"));
    }

    @Test public void oversizedUncompressedBlockIsRejectedBeforeWriting() {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        FileTransferBlock block = FileTransferBlock.newBuilder()
                .setData(ByteString.copyFrom(new byte[4194305])).build();
        assertEquals("数据块过大", assertThrows(IOException.class, () ->
                FilesTool.writeDownloadBlock(out, block, Long.MAX_VALUE, 0)).getMessage());
        assertEquals(0, out.size());
    }
}
