package com.meetdesk.mobile;

import android.net.Uri;
import hbb.MessageOuterClass.FileEntry;
import java.util.ArrayDeque;

final class FileLocation {
    final String device, name, path;
    final ArrayDeque<Uri> selections = new ArrayDeque<>();

    final ArrayDeque<FileEntry> downloads = new ArrayDeque<>();
    final java.util.Set<String> checkedDownloads = new java.util.HashSet<>();
    String downloadFilter = "";
    boolean reviewSelectedDownloads;
    Uri downloadFolder;
    String receiveDirectory;
    boolean browsing;
    TransferHistory.Position receivedPosition, sentPosition;
    String sentDirectory;
    final ArrayDeque<FilesTool.DirectoryVisit> previous = new ArrayDeque<>();
    final ArrayDeque<FilesTool.DirectoryVisit> forward = new ArrayDeque<>();
    FilesTool.DirectoryVisit current;

    FileLocation(String device, String name, String path) {
        this.device = device;
        this.name = name;
        this.path = path;
    }
}
