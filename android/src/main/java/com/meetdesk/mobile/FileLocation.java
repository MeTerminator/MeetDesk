package com.meetdesk.mobile;

import android.net.Uri;
import android.view.View;
import android.widget.ListView;
import hbb.MessageOuterClass.FileEntry;
import java.util.ArrayDeque;

final class FileLocation {
    final String device, name, path;
    final ArrayDeque<Uri> selections = new ArrayDeque<>();

    final ArrayDeque<FileEntry> downloads = new ArrayDeque<>();
    final java.util.Set<String> checkedDownloads = new java.util.HashSet<>();
    String downloadFilter = "";
    boolean reviewSelectedDownloads, reopenDownloadSelection;
    ListPosition downloadPosition, reviewPosition;

    static final class ListPosition {
        private final String name;
        private final int index, offset;

        ListPosition(ListView list) {
            index = list.getFirstVisiblePosition();
            View first = list.getChildAt(0);
            name = first != null && index >= 0 && index < list.getCount()
                    ? ((FileEntry) list.getItemAtPosition(index)).getName() : null;
            offset = first == null ? 0 : first.getTop() - list.getPaddingTop();
        }

        void restore(ListView list) {
            if (list.getCount() == 0) return;
            int row = Math.max(0, Math.min(index, list.getCount() - 1));
            if (name != null && !name.equals(((FileEntry) list.getItemAtPosition(row)).getName())) {
                for (int i = 0; i < list.getCount(); i++) {
                    if (name.equals(((FileEntry) list.getItemAtPosition(i)).getName())) {
                        row = i;
                        break;
                    }
                }
            }
            list.setSelectionFromTop(row, offset);
        }
    }

    Uri downloadFolder;
    String receiveDirectory;
    boolean browsing, historyFromQueue, sentFromQueue;
    FileLocation queueBrowserOrigin;
    TransferHistory.Position historyPosition, sentPosition;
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
