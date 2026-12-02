package com.meetdesk.mobile;

import static org.junit.Assert.assertEquals;
import hbb.MessageOuterClass.FileTransferDigest;
import org.junit.Test;

public class UploadResumeTest {
    @Test public void onlyMatchingPartialVersionCanResume() {
        FileTransferDigest.Builder partial = FileTransferDigest.newBuilder().setFileSize(1024)
                .setTransferredSize(513).setLastModified(100).setIsIdentical(true);
        assertEquals(513, FilesTool.resumeOffset(partial.build(), 1024, 100, true));
        assertEquals(0, FilesTool.resumeOffset(partial.build(), 1024, 100, false));
        assertEquals(0, FilesTool.resumeOffset(partial.build(), 1024, 101, true));
        assertEquals(0, FilesTool.resumeOffset(partial.build(), 1025, 100, true));
        assertEquals(0, FilesTool.resumeOffset(partial.clone().setFileNum(1).build(), 1024, 100, true));
        assertEquals(0, FilesTool.resumeOffset(partial.setIsIdentical(false).build(), 1024, 100, true));
    }

    @Test public void offsetFitsTheStagedFileAndProtocol() {
        long limit = 0xffffffffL;
        FileTransferDigest.Builder partial = FileTransferDigest.newBuilder().setFileSize(limit + 9)
                .setIsIdentical(true).setLastModified(10);
        assertEquals(limit, FilesTool.resumeOffset(partial.setTransferredSize(limit).build(), limit + 9, 10, true));
        assertEquals(0, FilesTool.resumeOffset(partial.setTransferredSize(limit + 1).build(), limit + 9, 10, true));
        assertEquals(0, FilesTool.resumeOffset(partial.setFileSize(100).setTransferredSize(101).build(), 100, 10, true));
    }
}
