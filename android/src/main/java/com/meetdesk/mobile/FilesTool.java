package com.meetdesk.mobile;

import android.app.AlertDialog;
import android.content.ContentValues;
import android.database.Cursor;
import android.os.Build;
import android.os.Environment;
import android.provider.MediaStore;
import android.net.Uri;
import android.provider.OpenableColumns;
import android.provider.DocumentsContract;
import android.view.inputmethod.EditorInfo;
import android.widget.*;

import com.google.protobuf.ByteString;

import hbb.MessageOuterClass.*;

import java.io.*;
import java.util.*;
import java.util.concurrent.*;

final class FilesTool implements DesktopSession.Tool {
    private final MainActivity ui;
    private final ListView entries;
    private final TextView empty;
    private final Button filter, sort, directoryMenu, go, up, back, forward;
    private final ArrayDeque<DirectoryVisit> previousVisits = new ArrayDeque<>();
    private final ArrayDeque<DirectoryVisit> nextVisits = new ArrayDeque<>();
    private DirectoryVisit departure, returningTo;

    static final class DirectoryVisit {
        final String path, filter;
        final boolean hidden, filterOpen;
        final int order;
        final FileLocation.ListPosition position;

        DirectoryVisit(FilesTool tool) {
            path = tool.directory;
            filter = tool.query;
            hidden = tool.showHidden;
            filterOpen = tool.searchRow.getVisibility() == android.view.View.VISIBLE;
            order = tool.sortOrder;
            position = new FileLocation.ListPosition(tool.entries);
        }
    }
    private boolean showHidden, requestedHidden;
    private boolean loadingDirectory, haveDirectory, refreshAfterLoad;
    private final DirectoryRows rows = new DirectoryRows();
    private final List<FileEntry> listed = new ArrayList<>();
    private final List<FileEntry> matches = new ArrayList<>();
    private String query = "";
    private String addressFile, addressReadError;
    private String revealDirectory, revealFile, revealFilter, locatedFile;
    private int editId;
    private Runnable onEditDone;
    private int sortOrder;
    private final EditText path, searchField;
    private final LinearLayout searchRow;
    private final ExecutorService files = Executors.newSingleThreadExecutor();
    private volatile Wire wire;
    private String directory = "", separator = "/";
    private volatile Transfer job;
    private volatile boolean closed;
    private final java.util.concurrent.atomic.AtomicInteger next =
            new java.util.concurrent.atomic.AtomicInteger();

    /** Stack on narrow pages and share the available width on wide pages. */
    static final class FileControls extends LinearLayout {
        private final int wideWidth;

        FileControls(MainActivity ui) {
            super(ui);
            wideWidth = ui.dp(640);
            setOrientation(VERTICAL);
        }

        @Override
        protected void onMeasure(int width, int height) {
            boolean wide = MeasureSpec.getSize(width) >= wideWidth;
            if (getOrientation() != (wide ? HORIZONTAL : VERTICAL)) {
                setOrientation(wide ? HORIZONTAL : VERTICAL);
                for (int i = 0; i < getChildCount(); i++) {
                    LayoutParams item = (LayoutParams) getChildAt(i).getLayoutParams();
                    item.width = wide ? 0 : LayoutParams.MATCH_PARENT;
                    item.weight = wide ? 1 : 0;
                }
            }
            super.onMeasure(width, height);
        }
    }

    private boolean downloadOffsets, uploadOffsets;
    private final android.content.SharedPreferences uploadRecovery;

    private static final class DownloadPart {
        File file, checkpoint;
        long size, modified;
    }

    static final class Transfer {
        final int id;
        final String name;
        final boolean upload;
        FileLocation batchLocation;
        Uri uploadSource;
        File temp;
        OutputStream out;
        volatile long size, received;
        long nextProgress;
        boolean sending, finishing, chooseSaveLocation;
        boolean preservePart;
        DownloadPart part;
        volatile boolean stopped;
        boolean uploadPaused, resumeUpload, needsUploadName;
        long uploadModified;
        String recoveryKey, recoveryValue;

        private boolean announced;

        synchronized boolean awaitReady(java.util.function.BooleanSupplier active) throws InterruptedIOException {
            while (uploadPaused && !stopped && active.getAsBoolean()) {
                try {
                    wait();
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    throw new InterruptedIOException("上传已中断");
                }
            }
            return !stopped && active.getAsBoolean();
        }

        // The file worker serializes the request and any subsequent Cancel.
        // Mark the handoff under the same lock as stopCurrent, not during staging.
        synchronized boolean beginRequest(java.util.function.BooleanSupplier active) throws InterruptedIOException {
            if (announced || !awaitReady(active)) return false;
            announced = true;
            return true;
        }

        synchronized boolean takeCancellation() {
            if (!announced) return false;
            announced = false;
            return true;
        }

        synchronized void setUploadPaused(boolean value) {
            uploadPaused = value;
            if (!value) notifyAll();
        }
        FileEntry download;
        String remotePath;

        Transfer(int id, String name, boolean upload) {
            this.id = id;
            this.name = name;
            this.upload = upload;
        }

        synchronized void discard() {
            try {
                if (out != null) out.close();
            } catch (IOException ignored) {
                if (part != null) part.modified = 0;
            }
            out = null;
            if (temp != null) temp.delete();
            if (part != null && !preservePart && part.file != null) part.file.delete();
        }
    }

    private final LinearLayout landing;
    private final LinearLayout browser, recordPage;
    private TransferHistory.Position sentPosition;
    private java.util.function.Supplier<TransferHistory.Position> currentHistory;
    private java.util.function.Supplier<FileLocation> downloadDraft;
    private String sentDirectory;
    private FileLocation queueBrowserOrigin, restoringQueueOrigin;
    private boolean sentFromQueue, restoreAfterLoad;
    private boolean recordReturnsToBrowser, historyFromQueue, choosingDestination;
    private final Button useDirectory;
    private Boolean pendingMediaChoice;
    private Button pauseQueue, cancelQueue, viewReceived, viewSent;
    private TextView queueContents, transferName, transferAmount;
    private LinearLayout transferCard;
    private ProgressBar transferProgress;
    private final Button destination;
    private final FileLocation initial;
    private final java.util.function.BiConsumer<FileLocation, Boolean> chooseUpload;
    private final TransferHistory history;
    private final Button queueButton, upload;
    private final ArrayDeque<Map.Entry<Uri, String>> waiting = new ArrayDeque<>();
    private final Map<Transfer, String> transferFailures = new LinkedHashMap<>();
    private LinearLayout failedRows;
    private final Button batch, directoryTransferStatus;
    private FileLocation downloadBatch;
    private int batchTotal;
    private int batchSaved, received, uploaded;
    private int sentHistoryCount, receivedHistoryCount;
    private boolean singleDownload;
    private AlertDialog uploadPrompt, exitPrompt;
    private boolean readingSelections, paused;
    private int selectionGeneration;
    private Transfer retry;
    // The transport worker can release its job before the UI receives the disconnect.
    private Transfer unconfirmedUpload;
    private final List<Uri> selections;

    FilesTool(
            MainActivity ui,
            LinearLayout body,
            android.view.View pageHeading,
            java.util.function.BiConsumer<FileLocation, Boolean> chooseUpload,
            FileLocation initial,
            TransferHistory history) {
        this.initial = initial;
        downloadBatch = initial;
        batchTotal = initial.downloadFolder == null ? 0 : downloadBatch.downloads.size();
        this.chooseUpload = chooseUpload;
        previousVisits.addAll(initial.previous);
        nextVisits.addAll(initial.forward);
        returningTo = initial.current;
        requestedHidden = returningTo != null && returningTo.hidden;
        selections = new ArrayList<>(initial.selections);
        this.history = history;
        sortOrder = ui.getSharedPreferences("file-browser", 0).getInt("sort-order", 0);
        uploadRecovery = ui.getSharedPreferences("upload-recovery", 0);
        this.ui = ui;
        landing = new LinearLayout(ui);
        landing.setOrientation(LinearLayout.VERTICAL);
        body.addView(landing, new LinearLayout.LayoutParams(-1, 0, 1));
        FileControls home = new FileControls(ui);
        android.graphics.drawable.GradientDrawable gap = new android.graphics.drawable.GradientDrawable();
        gap.setColor(android.graphics.Color.TRANSPARENT);
        gap.setSize(ui.dp(16), ui.dp(20));
        home.setDividerDrawable(gap);
        home.setShowDividers(LinearLayout.SHOW_DIVIDER_MIDDLE);
        ScrollView homeScroll = new ScrollView(ui);
        landing.addView(homeScroll, new LinearLayout.LayoutParams(-1, 0, 1));
        homeScroll.addView(home);
        LinearLayout actions = new LinearLayout(ui);
        actions.setBaselineAligned(false);
        home.addView(actions);
        browser = new LinearLayout(ui);
        browser.setOrientation(LinearLayout.VERTICAL);
        body.addView(browser, new LinearLayout.LayoutParams(-1, 0, 1));
        recordPage = new LinearLayout(ui);
        recordPage.setOrientation(LinearLayout.VERTICAL);
        body.addView(recordPage, new LinearLayout.LayoutParams(-1, 0, 1));
        path = new EditText(ui);
        path.setSingleLine();
        path.setHint("远端目录");
        FileControls navigation = new FileControls(ui);
        LinearLayout directoryToolbar = new LinearLayout(ui);
        directoryToolbar.setOrientation(LinearLayout.VERTICAL);
        browser.addView(directoryToolbar);
        directoryToolbar.addView(navigation);
        navigation.addView(path);
        LinearLayout nav = new LinearLayout(ui);
        navigation.addView(nav);
        back = ui.button("后退", () -> revisit(previousVisits));
        forward = ui.button("前进", () -> revisit(nextVisits));
        nav.addView(back, new LinearLayout.LayoutParams(0, -2, 1));
        nav.addView(forward, new LinearLayout.LayoutParams(0, -2, 1));
        go = ui.button("前往", () -> {
            ui.getSystemService(android.view.inputmethod.InputMethodManager.class)
                    .hideSoftInputFromWindow(path.getWindowToken(), 0);
            String target = enteredDirectory(path.getText().toString(), separator);
            String normalized = hostPath(target);
            int cut = normalized.lastIndexOf(separator);
            boolean absolute = normalized.startsWith(separator)
                    || (separator.equals("\\") && normalized.length() >= 3
                    && normalized.charAt(1) == ':' && normalized.charAt(2) == '\\');
            addressFile = !choosingDestination && absolute && cut >= 0 && cut + 1 < normalized.length()
                    ? normalized.substring(cut + 1) : null;
            browse(target);
        });
        path.setImeOptions(EditorInfo.IME_ACTION_GO
                | EditorInfo.IME_FLAG_NO_FULLSCREEN
                | EditorInfo.IME_FLAG_NO_EXTRACT_UI);
        path.setOnEditorActionListener((field, action, event) -> {
            if (action != EditorInfo.IME_ACTION_GO) return false;
            if (go.isEnabled()) go.performClick();
            return true;
        });
        nav.addView(go, new LinearLayout.LayoutParams(0, -2, 1));
        up = ui.button("上级", () -> browse(parentDirectory(directory, separator)));
        nav.addView(up, new LinearLayout.LayoutParams(0, -2, 1));
        upload = ui.button("上传", () -> {
            if (available()) chooseUpload.accept(location(directory), false);
        });
        nav.addView(upload, new LinearLayout.LayoutParams(0, -2, 1));
        for (int i = 0; i < nav.getChildCount(); i++)
            nav.getChildAt(i).setPadding(ui.dp(2), 0, ui.dp(2), 0);
        LinearLayout directoryActions = new LinearLayout(ui);
        directoryActions.setOrientation(LinearLayout.VERTICAL);
        directoryToolbar.addView(directoryActions);
        LinearLayout transfers = new LinearLayout(ui);
        directoryActions.addView(transfers);
        if (Build.VERSION.SDK_INT >= 30) {
            path.setOnFocusChangeListener((v, focused) -> {
                if (!focused) {
                    pageHeading.setVisibility(android.view.View.VISIBLE);
                    directoryActions.setVisibility(android.view.View.VISIBLE);
                }
                directoryToolbar.requestApplyInsets();
            });
            directoryToolbar.setOnApplyWindowInsetsListener((v, insets) -> {
                boolean editingPath = path.hasFocus() && insets.isVisible(android.view.WindowInsets.Type.ime())
                        && ui.getResources().getConfiguration().orientation
                        == android.content.res.Configuration.ORIENTATION_LANDSCAPE;
                int visibility = editingPath ? android.view.View.GONE : android.view.View.VISIBLE;
                pageHeading.setVisibility(visibility);
                directoryActions.setVisibility(visibility);
                return insets;
            });
        }
        batch = ui.button("多选下载", this::selectDownloads);
        directoryTransferStatus = ui.button("", this::showQueue);
        directoryActions.addView(directoryTransferStatus);
        filter = ui.button("筛选文件", () -> setSearchOpen(true));
        sort = ui.button("排序", this::chooseSortOrder);
        directoryMenu = ui.button("更多操作", this::showDirectoryMenu);
        for (Button button : new Button[]{batch, filter, sort, directoryMenu}) {
            button.setPadding(ui.dp(2), 0, ui.dp(2), 0);
            transfers.addView(button, new LinearLayout.LayoutParams(0, -2, 1));
        }
        searchRow = new LinearLayout(ui);
        searchRow.setVisibility(android.view.View.GONE);
        LinearLayout directoryPicker = new LinearLayout(ui);
        directoryPicker.setOrientation(LinearLayout.VERTICAL);
        browser.addView(directoryPicker, new LinearLayout.LayoutParams(-1, 0, 1));
        directoryPicker.addView(searchRow);
        searchField = new EditText(ui);
        searchField.setSingleLine();
        searchField.setHint("筛选当前目录");
        searchRow.addView(searchField, new LinearLayout.LayoutParams(0, -2, 1));
        searchRow.addView(ui.button("清除", () -> searchField.setText("")));
        searchRow.addView(ui.button("收起", () -> setSearchOpen(false)));
        searchField.addTextChangedListener(new android.text.TextWatcher() {
            public void beforeTextChanged(CharSequence s, int start, int count, int after) {}
            public void onTextChanged(CharSequence s, int start, int before, int count) {
                String value = s.toString().trim();
                if (query.equals(value)) return;
                query = value;
                updateMatches(true);
            }
            public void afterTextChanged(android.text.Editable s) {}
        });
        LinearLayout records = new LinearLayout(ui);
        records.setOrientation(LinearLayout.VERTICAL);
        LinearLayout historySection = new LinearLayout(ui);
        historySection.setOrientation(LinearLayout.VERTICAL);
        home.addView(historySection);
        TextView recordsTitle = new TextView(ui);
        recordsTitle.setText("传输记录");
        recordsTitle.setTextSize(17);
        recordsTitle.setTextColor(0xff202936);
        recordsTitle.setPadding(0, 0, 0, ui.dp(8));
        historySection.addView(recordsTitle);
        records.setBackground(ui.rounded(android.graphics.Color.WHITE, 12));
        records.setClipToOutline(true);
        historySection.addView(records);
        destination = ui.button("电脑接收目录", () -> chooseDestination(null));
        destination.setGravity(android.view.Gravity.START | android.view.Gravity.CENTER_VERTICAL);
        destination.setPadding(ui.dp(16), 0, ui.dp(16), 0);
        destination.setTextColor(0xff202936);
        android.graphics.drawable.Drawable directoryArrow = ui.getDrawable(R.drawable.file_page_next).mutate();
        directoryArrow.setBounds(0, 0, ui.dp(16), ui.dp(16));
        destination.setCompoundDrawablesRelative(null, null, directoryArrow, null);
        destination.setCompoundDrawablePadding(ui.dp(8));
        destination.setSingleLine();
        destination.setEllipsize(android.text.TextUtils.TruncateAt.MIDDLE);
        LinearLayout.LayoutParams locationRow = new LinearLayout.LayoutParams(-1, -2);
        locationRow.topMargin = ui.dp(16);
        landing.addView(destination, locationRow);
        Button photos = ui.button("发照片或视频", () -> startUpload(true));
        Button filesButton = ui.button("发送文件", () -> startUpload(false));
        Button downloads = ui.button("从电脑下载", () -> showBrowser(true));
        int[] icons = {R.drawable.file_send_media, R.drawable.file_send_document, R.drawable.file_download_to_phone};
        int index = 0;
        for (Button action : new Button[]{photos, filesButton, downloads}) {
            android.graphics.drawable.GradientDrawable circle = new android.graphics.drawable.GradientDrawable();
            circle.setShape(android.graphics.drawable.GradientDrawable.OVAL);
            circle.setColor(android.graphics.Color.WHITE);
            android.graphics.drawable.LayerDrawable icon = new android.graphics.drawable.LayerDrawable(
                    new android.graphics.drawable.Drawable[]{circle, ui.getDrawable(icons[index++])});
            int inset = ui.dp(12);
            icon.setLayerInset(1, inset, inset, inset, inset);
            icon.setBounds(0, 0, ui.dp(56), ui.dp(56));
            action.setCompoundDrawablesRelative(null, icon, null, null);
            action.setCompoundDrawablePadding(ui.dp(7));
            action.setTextSize(14);
            action.setTextColor(0xff202936);
            android.util.TypedValue ripple = new android.util.TypedValue();
            ui.getTheme().resolveAttribute(android.R.attr.selectableItemBackground, ripple, true);
            action.setBackgroundResource(ripple.resourceId);
            action.setPadding(ui.dp(2), ui.dp(8), ui.dp(2), ui.dp(8));
            LinearLayout.LayoutParams cell = new LinearLayout.LayoutParams(0, -2, 1);
            if (index > 1) cell.setMarginStart(ui.dp(6));
            actions.addView(action, cell);
        }
        useDirectory = ui.button("使用此目录", () -> {
            initial.receiveDirectory = directory;
            Boolean photosOnly = pendingMediaChoice;
            showBrowser(false);
            if (photosOnly != null) startUpload(photosOnly);
        });
        queueButton = ui.button("传输中 · 0", this::showQueue);
        Button sent = ui.button("已发送", () -> showSent(null));
        Button received = ui.button("已接收", () -> showReceived(null));
        for (Button button : new Button[] {queueButton, received, sent}) {
            button.setTextColor(0xff202936);
            button.setGravity(android.view.Gravity.START | android.view.Gravity.CENTER_VERTICAL);
            button.setPadding(ui.dp(16), 0, ui.dp(16), 0);
            if (records.getChildCount() > 0) {
                android.view.View divider = new android.view.View(ui);
                divider.setBackgroundColor(0xffe8edf3);
                LinearLayout.LayoutParams line = new LinearLayout.LayoutParams(-1, ui.dp(1));
                line.setMarginStart(ui.dp(16));
                records.addView(divider, line);
            }
            android.graphics.drawable.Drawable arrow = ui.getDrawable(R.drawable.file_page_next).mutate();
            arrow.setTint(0xff8591a2);
            arrow.setBounds(0, 0, ui.dp(16), ui.dp(16));
            button.setCompoundDrawablesRelative(null, null, arrow, null);
            records.addView(button, new LinearLayout.LayoutParams(-1, -2));
        }
        history.watchCounts(landing, (uploads, downloadsCount) -> {
            sentHistoryCount = uploads;
            receivedHistoryCount = downloadsCount;
            sent.setText("已发送 · " + uploads);
            received.setText("已接收 · " + downloadsCount);
            if (queueContents != null) renderQueue();
        });
        readingSelections = !initial.selections.isEmpty();
        renderQueue();
        FrameLayout contents = new FrameLayout(ui);
        directoryPicker.addView(contents, new LinearLayout.LayoutParams(-1, 0, 1));
        entries = new ListView(ui);
        entries.setDivider(null);
        contents.addView(entries);
        empty = new TextView(ui);
        empty.setGravity(android.view.Gravity.CENTER);
        empty.setText("正在读取目录…");
        contents.addView(empty);
        entries.setEmptyView(empty);
        entries.setAdapter(rows);
        useDirectory.setVisibility(android.view.View.GONE);
        FrameLayout directoryFooter = new FrameLayout(ui);
        directoryFooter.addView(useDirectory, new FrameLayout.LayoutParams(-1, -2));
        browser.addView(directoryFooter);
        FileFilterLayout.arrange(directoryPicker, searchRow, searchField, contents, directoryToolbar, directoryFooter);
        showBrowser(initial.browsing);
        sentPosition = initial.sentPosition;
        sentDirectory = initial.sentDirectory;
        sentFromQueue = initial.sentFromQueue;
        queueBrowserOrigin = initial.queueBrowserOrigin;
        if (readingSelections) showQueue();
        else if (initial.historyPosition != null) {
            historyFromQueue = initial.historyFromQueue;
            if (initial.historyPosition.sent) showSent(initial.historyPosition);
            else showReceived(initial.historyPosition);
        }
        showDirectoryLoading(initial.path);
        path.addTextChangedListener(new android.text.TextWatcher() {
            public void beforeTextChanged(CharSequence s, int start, int count, int after) {}
            public void onTextChanged(CharSequence s, int start, int before, int count) {
                if (!loadingDirectory) displayDirectoryState();
            }
            public void afterTextChanged(android.text.Editable s) {}
        });
    }

    private void showDirectoryMenu() {
        PopupMenu menu = new PopupMenu(ui, directoryMenu);
        menu.getMenu().add("刷新目录").setOnMenuItemClickListener(item -> {
            refreshDirectory();
            return true;
        });
        if (!directory.isEmpty() && !(separator.equals("\\") && directory.equals("/"))) {
            menu.getMenu().add("复制当前目录路径").setOnMenuItemClickListener(item -> {
                copyPath(hostPath(directory));
                return true;
            });
        }
        menu.getMenu().add(showHidden ? "不显示隐藏项" : "显示隐藏项").setOnMenuItemClickListener(item -> {
            browse(directory, !showHidden);
            return true;
        });
        menu.getMenu().add("新建目录").setEnabled(useDirectory.isEnabled()).setOnMenuItemClickListener(item -> {
            nameDialog("新建目录", "", false, (id, name) -> FileAction.newBuilder().setCreate(
                    FileDirCreate.newBuilder().setId(id).setPath(child(name))));
            return true;
        });
        if (!choosingDestination)
            menu.getMenu().add("照片与视频").setEnabled(upload.isEnabled()).setOnMenuItemClickListener(item -> {
                if (available()) chooseUpload.accept(location(directory), true);
                return true;
            });
        menu.show();
    }

    private void chooseSortOrder() {
        PopupMenu menu = new PopupMenu(ui, sort);
        String[] orders = {"名称 A–Z", "名称 Z–A", "最近修改", "文件从大到小"};
        for (int i = 0; i < orders.length; i++)
            menu.getMenu().add(1, i, i, orders[i]).setChecked(i == sortOrder);
        menu.getMenu().setGroupCheckable(1, true, true);
        menu.setOnMenuItemClickListener(item -> {
            sortOrder = item.getItemId();
            ui.getSharedPreferences("file-browser", 0).edit().putInt("sort-order", sortOrder).apply();
            sortEntries();
            updateMatches(true);
            return true;
        });
        menu.show();
    }

    private void startUpload(boolean photos) {
        if (initial.receiveDirectory == null) chooseDestination(photos);
        else if (available()) chooseUpload.accept(location(initial.receiveDirectory), photos);
    }

    private void chooseDestination(Boolean photosOnly) {
        showBrowser(true);
        pendingMediaChoice = photosOnly;
        setChoosingDestination(true);
        useDirectory.setText(photosOnly == null ? "使用此接收目录" : "发送到此目录");
        if (initial.receiveDirectory != null && !initial.receiveDirectory.equals(directory))
            browse(initial.receiveDirectory);
    }

    private void setChoosingDestination(boolean choosing) {
        if (choosingDestination == choosing) return;
        choosingDestination = choosing;
        int actions = choosing ? android.view.View.GONE : android.view.View.VISIBLE;
        upload.setVisibility(actions);
        batch.setVisibility(actions);
        useDirectory.setVisibility(choosing ? android.view.View.VISIBLE : android.view.View.GONE);
        updateMatches(true);
    }

    private void showBrowser(boolean show) {
        if (!show) {
            setSearchOpen(false);
            sentPosition = null;
            sentDirectory = null;
            if (locatedFile != null) {
                locatedFile = null;
                rows.notifyDataSetChanged();
            }
        }
        currentHistory = null;
        downloadDraft = null;
        recordPage.removeAllViews();
        queueContents = null;
        pendingMediaChoice = null;
        recordPage.setVisibility(android.view.View.GONE);
        setChoosingDestination(false);
        browser.setVisibility(show ? android.view.View.VISIBLE : android.view.View.GONE);
        landing.setVisibility(show ? android.view.View.GONE : android.view.View.VISIBLE);
    }

    private LinearLayout openRecordPage(String title) {
        if (recordPage.getVisibility() != android.view.View.VISIBLE)
            recordReturnsToBrowser = browser.getVisibility() == android.view.View.VISIBLE;
        if (browser.isShown()) {
            ui.getSystemService(android.view.inputmethod.InputMethodManager.class)
                    .hideSoftInputFromWindow(browser.getWindowToken(), 0);
        }
        queueContents = null;
        landing.setVisibility(android.view.View.GONE);
        browser.setVisibility(android.view.View.GONE);
        currentHistory = null;
        downloadDraft = null;
        recordPage.removeAllViews();
        recordPage.setVisibility(android.view.View.VISIBLE);
        TextView heading = new TextView(ui);
        heading.setText(title);
        heading.setTextSize(20);
        heading.setTextColor(0xff202936);
        heading.setPadding(0, ui.dp(8), 0, ui.dp(12));
        recordPage.addView(heading);
        return recordPage;
    }

    private FileLocation location(String source) {
        FileLocation location = new FileLocation(initial.device, initial.name, source);
        location.receiveDirectory = initial.receiveDirectory;
        location.sentPosition = sentPosition;
        location.sentDirectory = sentDirectory;
        location.sentFromQueue = sentFromQueue;
        location.queueBrowserOrigin = queueBrowserOrigin;
        location.browsing = browser.getVisibility() == android.view.View.VISIBLE;
        location.previous.addAll(previousVisits);
        location.forward.addAll(nextVisits);
        if (haveDirectory && directory.equals(source)) location.current = new DirectoryVisit(this);
        return location;
    }

    private void showSent(TransferHistory.Position restore) {
        currentHistory = history.show(openRecordPage("已发送"), true, restore, (target, name, position) -> {
            if (loadingDirectory) {
                ui.toolStatus("正在读取目录，请稍后再试");
                return;
            }
            // Locating a sent file reuses the directory browser behind the queue.
            // Keep its original visit until the user leaves the queue.
            sentFromQueue = historyFromQueue;
            if (sentFromQueue && recordReturnsToBrowser && queueBrowserOrigin == null && haveDirectory)
                queueBrowserOrigin = location(directory);
            historyFromQueue = false;
            showBrowser(true);
            sentPosition = position;
            sentDirectory = target;
            revealDirectory = target;
            revealFile = name;
            revealFilter = "";
            browse(target, showHidden || name.startsWith("."));
        });
    }

    private void showReceived(TransferHistory.Position restore) {
        currentHistory = history.show(openRecordPage("已接收"), false, restore, (file, name, position) -> {
            if (available()) openReceived(Uri.parse(file), position);
        });
    }

    private void openReceived(Uri uri, TransferHistory.Position position) {
        FileLocation resume = location(directory);
        resume.historyPosition = position;
        resume.historyFromQueue = historyFromQueue;
        resume.browsing = recordReturnsToBrowser;
        android.view.View records = recordPage.getChildAt(0);
        task(() -> {
            String mime;
            android.content.ContentResolver resolver = ui.getContentResolver();
            try (android.content.res.AssetFileDescriptor file = resolver.openAssetFileDescriptor(uri, "r")) {
                if (file == null) throw new IOException();
                mime = resolver.getType(uri);
            } catch (IOException | RuntimeException e) {
                ui.runOnUiThread(() -> {
                    if (!closed) ui.toolStatus(e instanceof SecurityException
                            ? "文件读取权限已失效" : "无法读取文件，请检查文件是否已移动或删除");
                });
                return;
            }
            ui.runOnUiThread(() -> {
                if (!closed && available() && records.getParent() == recordPage) ui.openReceived(uri, mime, resume);
            });
        });
    }

    private void showQueue() {
        openRecordPage("传输队列");
        ScrollView scroll = new ScrollView(ui);
        LinearLayout items = new LinearLayout(ui);
        items.setOrientation(LinearLayout.VERTICAL);
        scroll.addView(items);
        transferCard = new LinearLayout(ui);
        transferCard.setOrientation(LinearLayout.VERTICAL);
        transferCard.setPadding(ui.dp(16), ui.dp(12), ui.dp(16), ui.dp(12));
        transferCard.setBackground(ui.rounded(android.graphics.Color.WHITE, 12));
        items.addView(transferCard);
        transferName = new TextView(ui);
        transferName.setTextSize(17);
        transferName.setTextColor(0xff202936);
        transferName.setSingleLine();
        transferName.setEllipsize(android.text.TextUtils.TruncateAt.MIDDLE);
        transferCard.addView(transferName);
        transferProgress = new ProgressBar(ui, null, android.R.attr.progressBarStyleHorizontal);
        transferCard.addView(transferProgress);
        transferAmount = new TextView(ui);
        transferAmount.setTextSize(14);
        transferAmount.setTextColor(0xff536273);
        transferCard.addView(transferAmount);
        queueContents = new TextView(ui);
        queueContents.setTextSize(16);
        queueContents.setPadding(ui.dp(8), ui.dp(12), ui.dp(8), ui.dp(12));
        items.addView(queueContents);
        failedRows = new LinearLayout(ui);
        failedRows.setOrientation(LinearLayout.VERTICAL);
        items.addView(failedRows);
        for (Map.Entry<Transfer, String> failure : transferFailures.entrySet())
            addFailedRow(failure.getKey(), failure.getValue());
        recordPage.addView(scroll, new LinearLayout.LayoutParams(-1, 0, 1));
        LinearLayout controls = new LinearLayout(ui);
        recordPage.addView(controls);
        pauseQueue = ui.button("全部暂停", () -> {
            if (paused) {
                paused = false;
                Transfer current = job;
                if (current != null && current.upload) current.setUploadPaused(false);
                nextTransfer();
            } else {
                paused = true;
                stopCurrent(true);
                renderQueue();
            }
        });
        cancelQueue = ui.button("全部取消", () -> {
            new AlertDialog.Builder(ui).setMessage("取消当前文件及队列中所有待传文件？")
                    .setNegativeButton("返回", null)
                    .setPositiveButton("全部取消", (d, which) -> {
                        paused = false;
                        discardRetry();
                        selectionGeneration++;
                        readingSelections = false;
                        initial.selections.clear();
                        waiting.clear();
                        downloadBatch.downloads.clear();
                        stopCurrent(false);
                        renderQueue();
                    }).show();
        });
        viewReceived = ui.button("查看已接收文件", () -> {
            historyFromQueue = true;
            showReceived(null);
        });
        viewSent = ui.button("查看已发送文件", () -> {
            historyFromQueue = true;
            showSent(null);
        });
        controls.addView(viewSent, new LinearLayout.LayoutParams(0, -2, 1));
        controls.addView(viewReceived, new LinearLayout.LayoutParams(0, -2, 1));
        controls.addView(pauseQueue, new LinearLayout.LayoutParams(0, -2, 1));
        controls.addView(cancelQueue, new LinearLayout.LayoutParams(0, -2, 1));
        renderQueue();
    }

    private void stopCurrent(boolean requeue) {
        Transfer j = job;
        if (j == null) return;
        synchronized (j) {
            if (j.finishing || j.stopped) return;
            if (requeue && j.upload) {
                j.setUploadPaused(true);
                return;
            }
            j.preservePart = requeue && downloadOffsets;
            j.stopped = true;
            job = null;
            if (!requeue && unconfirmedUpload == j) unconfirmedUpload = null;
            j.setUploadPaused(false);
        }
        if (requeue) retry = j;
        try {
            files.execute(() -> {
                try {
                    if (!closed && j.takeCancellation())
                        action(FileAction.newBuilder().setCancel(FileTransferCancel.newBuilder().setId(j.id)));
                } catch (IOException e) {
                    if (!closed) ui.toolStatus(e.getMessage());
                } finally {
                    forgetUpload(j);
                    j.discard();
                }
            });
        } catch (RejectedExecutionException ignored) {
            j.discard();
        }
    }

    private void discardRetry() {
        Transfer item = retry;
        retry = null;
        if (item != null && item.preservePart) files.execute(() -> {
            if (item.part.file != null) item.part.file.delete();
        });
    }

    private int pendingTransfers() {
        return waiting.size() + downloadBatch.downloads.size() + (job == null ? 0 : 1)
                + (retry == null ? 0 : 1) + (readingSelections ? initial.selections.size() : 0);
    }

    FileLocation reconnectLocation() {
        if (downloadDraft != null) return downloadDraft.get();
        if (!haveDirectory && initial.reopenDownloadSelection) return initial;
        FileLocation resume = location(haveDirectory ? directory : initial.path);
        if (!haveDirectory) resume.current = initial.current;
        if (recordPage.getVisibility() == android.view.View.VISIBLE) {
            resume.browsing = recordReturnsToBrowser;
            if (currentHistory != null) {
                resume.historyPosition = currentHistory.get();
                resume.historyFromQueue = historyFromQueue;
            }
        }
        return resume;
    }

    FileLocation unfinishedUploads() {
        LinkedHashSet<Uri> remaining = new LinkedHashSet<>();
        if (unconfirmedUpload != null) remaining.add(unconfirmedUpload.uploadSource);
        for (Map.Entry<Uri, String> item : waiting) remaining.add(item.getKey());
        if (readingSelections) remaining.addAll(initial.selections);
        for (Transfer failed : transferFailures.keySet()) {
            if (failed.upload) remaining.add(failed.uploadSource);
        }
        if (remaining.isEmpty()) return null;
        // Browsing can move elsewhere while uploads keep their original destination.
        FileLocation resume = new FileLocation(initial.device, initial.name, initial.path);
        resume.browsing = true;
        resume.receiveDirectory = initial.receiveDirectory;
        resume.current = initial.current;
        resume.previous.addAll(initial.previous);
        resume.forward.addAll(initial.forward);
        resume.selections.addAll(remaining);
        return resume;
    }

    FileLocation unfinishedDownloadSelection() {
        if (downloadBatch.current == null) return null;
        FileLocation selection = new FileLocation(initial.device, initial.name, downloadBatch.path);
        selection.current = downloadBatch.current;
        selection.browsing = true;
        selection.receiveDirectory = initial.receiveDirectory;
        selection.previous.addAll(downloadBatch.previous);
        selection.forward.addAll(downloadBatch.forward);
        selection.downloadFilter = downloadBatch.downloadFilter;
        selection.downloadPosition = downloadBatch.downloadPosition;
        selection.reviewSelectedDownloads = true;
        // A second connection can fail before it receives the directory for review.
        if (!downloadBatch.reopenDownloadSelection) selection.checkedDownloads.addAll(downloadBatch.checkedDownloads);
        for (FileEntry entry : downloadBatch.downloads) selection.checkedDownloads.add(entry.getName());
        Transfer active = job != null ? job : retry;
        if (active != null && active.batchLocation == downloadBatch) selection.checkedDownloads.add(active.name);
        for (Transfer failed : transferFailures.keySet()) {
            if (failed.batchLocation == downloadBatch) selection.checkedDownloads.add(failed.name);
        }
        return selection.checkedDownloads.isEmpty() ? null : selection;
    }

    String interruptedSummary() {
        ArrayList<String> lines = new ArrayList<>();
        lines.add("本次已确认发送 " + uploaded + " 项 · 已保存到手机 " + received + " 项");
        Transfer active = job != null ? job : retry;
        if (active == null) active = unconfirmedUpload;
        if (active != null) lines.add("未确认完成 · " + active.name);
        for (Map.Entry<Uri, String> item : waiting) lines.add("等待发送 · " + item.getValue());
        for (FileEntry entry : downloadBatch.downloads) lines.add("等待接收 · " + entry.getName());
        if (readingSelections) lines.add("尚未读取完所选文件");
        for (String detail : transferFailures.values()) lines.add("失败 · " + detail);
        if (lines.size() > 1) lines.add("重新连接后，可在原目录重新选择需要传输的文件。");
        return android.text.TextUtils.join("\n\n", lines);
    }

    void requestExit(Runnable exit) {
        if (exitPrompt != null || closed) return;
        if (pendingTransfers() == 0) {
            exit.run();
            return;
        }
        exitPrompt = new AlertDialog.Builder(ui)
                .setTitle("退出文件传输？")
                .setMessage("退出后，当前传输会中断，等待中的文件也会移出队列。")
                .setNegativeButton("留在此页", null)
                .setPositiveButton("退出传输", (dialog, which) -> exit.run())
                .create();
        exitPrompt.setOnDismissListener(dialog -> exitPrompt = null);
        exitPrompt.show();
    }

    private void renderQueue() {
        if (closed) return;
        Transfer current = job;
        int count = pendingTransfers();
        queueButton.setText("传输中 · " + count + (transferFailures.isEmpty() ? "" : " · 失败 " + transferFailures.size()));
        String batchSummary = "本批已保存 " + batchSaved + " / " + batchTotal + " 项";
        if (singleDownload) {
            String status = "本次已接收 " + received + " 项";
            if (count > 0) status = paused ? "已暂停" : "传输中 · " + count;
            else if (!transferFailures.isEmpty()) status += " · 失败 " + transferFailures.size();
            directoryTransferStatus.setText(status + " · 查看传输");
        } else if (batchTotal > 0) directoryTransferStatus.setText(batchSummary + " · 查看传输");
        directoryTransferStatus.setVisibility(singleDownload || batchTotal > 0 ? android.view.View.VISIBLE : android.view.View.GONE);
        if (count == 0) paused = false;
        if (queueContents == null) return;
        viewSent.setVisibility(count == 0 && sentHistoryCount > 0 ? android.view.View.VISIBLE : android.view.View.GONE);
        boolean showReceived = count == 0 && receivedHistoryCount > 0;
        viewReceived.setVisibility(showReceived ? android.view.View.VISIBLE : android.view.View.GONE);
        int activeControls = count > 0 ? android.view.View.VISIBLE : android.view.View.GONE;
        pauseQueue.setVisibility(activeControls);
        cancelQueue.setVisibility(activeControls);
        pauseQueue.setText(paused ? "全部继续" : "全部暂停");
        ArrayList<String> lines = new ArrayList<>();
        Transfer displayed = current != null ? current : retry;
        transferCard.setVisibility(displayed == null ? android.view.View.GONE : android.view.View.VISIBLE);
        if (displayed != null) {
            transferName.setText(displayed.name);
            long size = displayed.size;
            long bytes = displayed.received;
            String state = paused ? "已暂停" : displayed.upload ? "正在发送" : "正在接收";
            transferProgress.setIndeterminate(size <= 0 && !paused);
            int percent = size > 0 ? (int) Math.min(100, Math.round(100.0 * bytes / size)) : 0;
            transferProgress.setProgress(percent);
            String amount = android.text.format.Formatter.formatShortFileSize(ui, bytes);
            if (size > 0) amount += " / " + android.text.format.Formatter.formatShortFileSize(ui, size) + " · " + percent + "%";
            transferAmount.setText(state + " · " + amount);
        }
        if (retry != null) lines.add(retry.preservePart ? "继续时核对文件并续传" : "继续时重新传输此文件");
        else if (paused && current == null) lines.add("队列已暂停");
        if (readingSelections) lines.add("正在读取所选文件…");
        for (Map.Entry<Uri, String> item : waiting) lines.add("等待发送 · " + item.getValue());
        for (FileEntry entry : downloadBatch.downloads) lines.add("等待接收 · " + entry.getName());
        Transfer download = current != null ? current : retry;
        if (downloadOffsets && download != null && !download.upload && download.received > 0)
            lines.add("断线后，重新连接此设备并下载同一文件可继续传输。");
        if (uploadOffsets && current != null && current.upload && current.received > 0)
            lines.add("断线后，在同一远端目录重新选择原文件，可从主机保留的位置继续发送。");
        if (batchTotal > 0) {
            boolean completed = count == 0 && batchSaved == batchTotal;
            lines.add(completed ? "下载完成 · " + batchSummary : batchSummary);
        }
        if (received > batchSaved) lines.add("本次已接收 " + received + " 项");
        if (uploaded > 0) lines.add("本次已发送 " + uploaded + " 项");
        if (count == 0 && batchTotal == 0 && uploaded == 0 && received == 0) lines.add("暂无进行中的传输");
        if (!transferFailures.isEmpty()) {
            lines.add("本次连接失败的文件 · " + transferFailures.size());
            for (int i = 0; i < failedRows.getChildCount(); i++)
                failedRows.getChildAt(i).setEnabled(count == 0);
        }
        String details = android.text.TextUtils.join("\n\n", lines);
        if (!android.text.TextUtils.equals(queueContents.getText(), details)) queueContents.setText(details);
    }

    private void addFailedRow(Transfer item, String detail) {
        String title = (item.upload ? "重试发送" : "重试下载") + " · " + detail;
        Button button = ui.button(title, () -> {
            if (closed || !available() || transferFailures.remove(item) == null) return;
            failedRows.removeView(failedRows.findViewWithTag(item));
            if (item.needsUploadName) {
                initial.selections.add(item.uploadSource);
                readingSelections = true;
                renderQueue();
                int generation = ++selectionGeneration;
                task(() -> readSelections(Collections.singletonList(item.uploadSource), generation));
            } else if (item.upload) {
                waiting.addLast(new AbstractMap.SimpleImmutableEntry<>(item.uploadSource, item.name));
                nextTransfer();
            } else {
                startDownload(item.remotePath, item.download, item.batchLocation, null, item.chooseSaveLocation);
            }
        });
        button.setTag(item);
        button.setGravity(android.view.Gravity.START | android.view.Gravity.CENTER_VERTICAL);
        failedRows.addView(button);
    }

    static String enteredDirectory(String value, String separator) {
        // Explorer's Copy as path encloses the entire path in double quotes.
        if (separator.equals("\\")) {
            String trimmed = value.trim();
            if (trimmed.length() > 2 && trimmed.startsWith("\"") && trimmed.endsWith("\""))
                return trimmed.substring(1, trimmed.length() - 1);
        }
        return value;
    }

    static String parentDirectory(String path, String separator) {
        boolean windows = separator.equals("\\");
        if (windows && (path.isEmpty() || path.equals("/"))) return "/";
        String dir = windows ? path.replace('/', '\\') : path;
        while (dir.endsWith(separator) && dir.length() > 1)
            dir = dir.substring(0, dir.length() - 1);
        int cut = dir.lastIndexOf(separator);
        if (windows && dir.startsWith("\\\\") && dir.indexOf('\\', 2) >= cut) return "/";
        if (cut < 1) return "/";
        String parent = dir.substring(0, cut);
        if (windows && parent.length() == 2 && parent.endsWith(":")) return parent + separator;
        return parent;
    }

    private void setDirectoryWritable(boolean enabled) {
        upload.setEnabled(enabled);
        useDirectory.setEnabled(enabled);
    }

    private String hostPath(String path) {
        return separator.equals("\\") ? path.replace('/', '\\') : path;
    }

    private String child(String name) {
        String base = hostPath(directory);
        return base + (base.endsWith(separator) ? "" : separator) + name;
    }

    private interface NamedAction {
        FileAction.Builder request(int id, String name);
    }

    private void nameDialog(String title, String initial, boolean keepExtension, NamedAction action) {
        if (!available()) return;
        EditText field = new EditText(ui);
        field.setSingleLine(true);
        field.setImeOptions(EditorInfo.IME_ACTION_DONE
                | EditorInfo.IME_FLAG_NO_EXTRACT_UI
                | EditorInfo.IME_FLAG_NO_FULLSCREEN);
        field.setText(initial);
        int dot = initial.lastIndexOf('.');
        int end = keepExtension && dot > 0 && dot < initial.length() - 1 ? dot : initial.length();
        field.setSelection(0, end);
        AlertDialog dialog = new AlertDialog.Builder(ui)
                .setTitle(title)
                .setView(field)
                .setNegativeButton("取消", null)
                .setPositiveButton("确定", null)
                .create();
        field.requestFocus();
        dialog.getWindow().setSoftInputMode(android.view.WindowManager.LayoutParams.SOFT_INPUT_STATE_ALWAYS_VISIBLE);
        dialog.show();
        Button confirm = dialog.getButton(AlertDialog.BUTTON_POSITIVE);
        MainActivity.submitOnDone(field, confirm);
        confirm.setOnClickListener(v -> {
            String name = field.getText().toString();
            String error = destinationNameError(name, separator.equals("\\"));
            if (error != null) {
                field.setError(error);
                return;
            }
            if (initial.equals(name)) {
                dialog.dismiss();
                return;
            }
            for (FileEntry entry : listed) {
                String existing = entry.getName();
                if (existing.equals(initial)) continue;
                if (existing.equals(name) || (separator.equals("\\") && existing.equalsIgnoreCase(name))) {
                    field.setError("当前目录已有同名文件或文件夹");
                    return;
                }
            }
            dialog.dismiss();
            editId = next.incrementAndGet();
            FileAction.Builder request = action.request(editId, name);
            String editedDirectory = directory;
            String filterAtSubmit = query;
            onEditDone = () -> {
                if (loadingDirectory || !directory.equals(editedDirectory) || !query.equals(filterAtSubmit)
                        || browser.getVisibility() != android.view.View.VISIBLE) {
                    refreshDirectory();
                    return;
                }
                revealDirectory = directory;
                revealFile = name;
                revealFilter = name.toLowerCase(Locale.ROOT).contains(query.toLowerCase(Locale.ROOT)) ? query : name;
                browse(directory, showHidden || name.startsWith("."));
            };
            task(() -> action(request));
        });
    }

    private void copyPath(String full) {
        android.content.ClipboardManager clipboard = ui.getSystemService(android.content.ClipboardManager.class);
        clipboard.setPrimaryClip(android.content.ClipData.newPlainText("电脑路径", full));
        if (Build.VERSION.SDK_INT < 33) Toast.makeText(ui, "已复制路径", Toast.LENGTH_SHORT).show();
    }

    private static final String DOWNLOAD_DIRECTORY = Environment.DIRECTORY_DOWNLOADS + "/MeetDesk";

    private void showEntryDetails(FileEntry entry) {
        if (!available()) return;
        String name = entry.getName();
        String full = entryPath(entry);
        boolean folder = entry.getEntryTypeValue() < 4;
        LinearLayout page = openRecordPage(folder ? "文件夹详情" : "文件详情");
        ScrollView scroll = new ScrollView(ui);
        page.addView(scroll, new LinearLayout.LayoutParams(-1, 0, 1));
        LinearLayout details = new LinearLayout(ui);
        details.setOrientation(LinearLayout.VERTICAL);
        scroll.addView(details);
        String type;
        switch (entry.getEntryType()) {
            case Dir: type = "文件夹"; break;
            case DirLink: type = "文件夹链接"; break;
            case FileLink: type = "文件链接"; break;
            default: type = "文件"; break;
        }
        StringBuilder info = new StringBuilder("电脑路径 · ").append(full).append("\n类型 · ").append(type);
        if (entry.getIsHidden()) info.append("\n属性 · 隐藏");
        if (entry.getEntryTypeValue() >= 4)
            info.append("\n大小 · ").append(java.text.NumberFormat.getIntegerInstance().format(entry.getSize())).append(" 字节");
        long modified = entry.getModifiedTime();
        if (modified > 0 && modified <= Long.MAX_VALUE / 1000)
            info.append("\n修改时间 · ").append(java.text.DateFormat.getDateTimeInstance().format(new Date(modified * 1000)));
        TextView metadata = new TextView(ui);
        metadata.setText(info);
        metadata.setTextIsSelectable(true);
        metadata.setTextColor(0xff202936);
        metadata.setTextSize(16);
        metadata.setPadding(ui.dp(12), ui.dp(12), ui.dp(12), ui.dp(12));
        details.addView(metadata);
        if (!folder) {
            boolean publicDownloads = Build.VERSION.SDK_INT >= 29;
            Button save = ui.button(publicDownloads ? "下载到 " + DOWNLOAD_DIRECTORY : "下载到手机", () -> {
                showBrowser(true);
                download(full, entry, false);
            });
            save.setBackgroundTintList(android.content.res.ColorStateList.valueOf(0xff275edf));
            save.setTextColor(android.graphics.Color.WHITE);
            details.addView(save);
            if (publicDownloads) details.addView(ui.button("另存为…", () -> {
                showBrowser(true);
                download(full, entry, true);
            }));
        }
        details.addView(ui.button("复制路径", () -> copyPath(full)));
        details.addView(ui.button("重命名", () -> nameDialog("重命名", name, !folder, (id, n) -> {
            showBrowser(true);
            return FileAction.newBuilder().setRename(FileRename.newBuilder().setId(id).setPath(full).setNewName(n));
        })));
        Button delete = ui.button("删除", () -> new AlertDialog.Builder(ui)
                .setMessage("删除" + name + "？")
                .setNegativeButton("取消", null)
                .setPositiveButton("删除", (dialog, which) -> {
                    showBrowser(true);
                    task(() -> {
                        int id = next.incrementAndGet();
                        FileAction.Builder remove = FileAction.newBuilder();
                        if (folder) remove.setRemoveDir(FileRemoveDir.newBuilder().setId(id).setPath(full));
                        else remove.setRemoveFile(FileRemoveFile.newBuilder().setId(id).setPath(full));
                        action(remove);
                    });
                }).show());
        delete.setTextColor(0xffac2b28);
        details.addView(delete);
    }

    private boolean available() {
        if (wire == null || job != null || retry != null || paused || readingSelections || !waiting.isEmpty() || !downloadBatch.downloads.isEmpty()) {
            ui.toolStatus("请等待当前操作结束");
            return false;
        }
        return true;
    }

    private void task(Work work) {
        Transfer owner = job;
        if (closed) return;
        try {
            files.execute(
                    () -> {
                        try {
                            if (!closed) work.run();
                        } catch (Exception e) {
                            if (owner != null && owner.stopped) return;
                            if (owner == null) ui.toolStatus(e.getMessage());
                            else cancel(owner, false, e.getMessage());
                        }
                    });
        } catch (RejectedExecutionException ignored) {
        }
    }

    interface Work {
        void run() throws Exception;
    }

    private void showDirectoryLoading(String target) {
        loadingDirectory = true;
        path.setError(null);
        path.setText(target);
        displayDirectoryState();
    }

    private void displayDirectoryState() {
        boolean editing = !loadingDirectory && !directory.contentEquals(path.getText());
        boolean confirmed = haveDirectory && !loadingDirectory && !editing;
        destination.setText(initial.receiveDirectory == null ? "选择电脑接收目录" : "电脑接收目录  ·  " + initial.receiveDirectory);
        path.setEnabled(!loadingDirectory);
        go.setEnabled(!loadingDirectory);
        back.setEnabled(!loadingDirectory && !previousVisits.isEmpty());
        forward.setEnabled(!loadingDirectory && !nextVisits.isEmpty());
        up.setEnabled(!loadingDirectory && haveDirectory);
        batch.setEnabled(confirmed && listed.stream().anyMatch(e -> e.getEntryTypeValue() >= 4 && validName(e.getName())));
        filter.setEnabled(confirmed);
        directoryMenu.setEnabled(confirmed);
        sort.setEnabled(confirmed);
        setDirectoryWritable(confirmed && (!separator.equals("\\") || !directory.equals("/")));
        boolean showRows = confirmed && !matches.isEmpty();
        entries.setVisibility(showRows ? android.view.View.VISIBLE : android.view.View.GONE);
        empty.setVisibility(showRows ? android.view.View.GONE : android.view.View.VISIBLE);
        if (loadingDirectory) empty.setText("正在读取目录…");
        else if (editing) empty.setText("点「前往」打开此路径");
        else if (!haveDirectory) empty.setText("目录读取失败，请输入路径重试");
        else if (choosingDestination) empty.setText(query.isEmpty() ? "没有子文件夹" : "没有匹配的子文件夹");
        else empty.setText(query.isEmpty() ? "目录为空" : "没有匹配「" + query + "」的文件或文件夹");
    }

    private void finishDirectoryLoad() {
        if (haveDirectory) path.setText(directory);
        loadingDirectory = false;
        displayDirectoryState();
        if (refreshAfterLoad) {
            refreshAfterLoad = false;
            if (haveDirectory) browse(directory);
        }
    }

    private void directoryReadError(String reason) {
        if (closed) return;
        if (addressFile != null && addressReadError == null) {
            // Keep the departure visit intact until the parent confirms a matching file.
            addressReadError = reason;
            readDirectory(parentDirectory(path.getText().toString(), separator), true);
        } else directoryFailed(addressReadError == null ? reason : addressReadError);
    }

    private void directoryFailed(String reason) {
        if (closed) return;
        addressFile = addressReadError = null;
        if (revealDirectory != null && sentPosition != null) sentDirectory = directory;
        revealDirectory = revealFile = null;
        if (departure != null && departure.filterOpen) searchRow.setVisibility(android.view.View.VISIBLE);
        departure = returningTo = null;
        restoringQueueOrigin = null;
        String failed = path.getText().toString();
        finishDirectoryLoad();
        if (restoreAfterLoad) {
            restoreQueueDirectory();
            return;
        }
        String message = "无法读取" + (failed.isEmpty() ? "目录" : " " + failed) + " · " + reason;
        path.setError(message);
        Toast.makeText(ui, message, Toast.LENGTH_LONG).show();
    }

    private void refreshDirectory() {
        ui.runOnUiThread(() -> {
            if (closed) return;
            if (loadingDirectory) refreshAfterLoad = true;
            else if (haveDirectory) browse(directory);
        });
    }

    private void browse(String target) {
        browse(target, showHidden);
    }

    private void browse(String target, boolean includeHidden) {
        requestDirectory(target, includeHidden, null);
    }

    boolean navigateBack() {
        if (recordPage.getVisibility() == android.view.View.VISIBLE) {
            if (historyFromQueue) {
                historyFromQueue = false;
                showQueue();
            } else {
                showBrowser(recordReturnsToBrowser);
                if (recordReturnsToBrowser && queueBrowserOrigin != null) restoreQueueDirectory();
            }
            return true;
        }
        if (closed || browser.getVisibility() != android.view.View.VISIBLE) return false;
        if (searchRow.getVisibility() == android.view.View.VISIBLE) {
            setSearchOpen(false);
            return true;
        }
        if (haveDirectory && !loadingDirectory && !directory.contentEquals(path.getText())) {
            path.setText(directory);
            path.setSelection(path.length());
            path.setError(null);
            ui.getSystemService(android.view.inputmethod.InputMethodManager.class)
                    .hideSoftInputFromWindow(path.getWindowToken(), 0);
            return true;
        }
        if (sentPosition != null && (revealDirectory != null || directory.equals(sentDirectory)
                || (separator.equals("\\") && directory.equalsIgnoreCase(sentDirectory)) || previousVisits.isEmpty())) {
            TransferHistory.Position restore = sentPosition;
            revealDirectory = revealFile = null;
            showBrowser(false);
            showSent(restore);
            historyFromQueue = sentFromQueue;
            recordReturnsToBrowser = sentFromQueue && queueBrowserOrigin != null;
            sentFromQueue = false;
            return true;
        }
        if (choosingDestination || previousVisits.isEmpty()) showBrowser(false);
        else revisit(previousVisits);
        return true;
    }

    private void restoreQueueDirectory() {
        if (loadingDirectory) {
            restoreAfterLoad = true;
            return;
        }
        FileLocation origin = queueBrowserOrigin;
        queueBrowserOrigin = null;
        restoreAfterLoad = false;
        restoringQueueOrigin = origin;
        requestDirectory(origin.path, origin.current.hidden, origin.current);
    }

    private void revisit(ArrayDeque<DirectoryVisit> visits) {
        DirectoryVisit visit = visits.peekLast();
        if (visit != null) requestDirectory(visit.path, visit.hidden, visit);
    }

    private void requestDirectory(String target, boolean includeHidden, DirectoryVisit visit) {
        if (wire == null || loadingDirectory || closed) return;
        departure = haveDirectory ? new DirectoryVisit(this) : null;
        if (!directory.equals(target)) setSearchOpen(false);
        returningTo = visit;
        requestedHidden = includeHidden;
        showDirectoryLoading(target);
        readDirectory(target, includeHidden);
    }

    private void readDirectory(String target, boolean includeHidden) {
        task(() -> {
            try {
                action(FileAction.newBuilder().setReadDir(ReadDir.newBuilder().setPath(target).setIncludeHidden(includeHidden)));
            } catch (IOException e) {
                ui.runOnUiThread(() -> directoryFailed(e.getMessage()));
            }
        });
    }

    public void connected(Wire w, PeerInfo info) throws IOException {
        wire = w;
        String platform = info.getPlatform();
        boolean desktop = "windows".equalsIgnoreCase(platform) || "linux".equalsIgnoreCase(platform)
                || "macos".equalsIgnoreCase(platform);
        uploadOffsets = desktop && DesktopSession.versionAtLeast(info.getVersion(), 1, 4, 2);
        downloadOffsets = desktop && DesktopSession.versionAtLeast(info.getVersion(), 1, 4, 2);
        if (!downloadOffsets && !info.getPlatformAdditions().isEmpty()) {
            try { downloadOffsets = new org.json.JSONObject(info.getPlatformAdditions()).optBoolean("meetdesk_download_offsets"); }
            catch (org.json.JSONException ignored) {}
        }
        separator = info.getPlatform().equalsIgnoreCase("windows") ? "\\" : "/";
        action(
                FileAction.newBuilder()
                        .setReadDir(
                                ReadDir.newBuilder().setPath(initial.path).setIncludeHidden(requestedHidden)));
        if (!selections.isEmpty()) task(() -> readSelections(selections, 0));
        else if (initial.downloadFolder != null) ui.runOnUiThread(this::nextTransfer);
    }

    private void action(FileAction.Builder a) throws IOException {
        wire.send(Message.newBuilder().setFileAction(a).build());
    }

    private void response(FileResponse.Builder r) throws IOException {
        wire.send(Message.newBuilder().setFileResponse(r).build());
    }

    private void list(FileDirectory dir) {
        if (closed) return;
        boolean changed = !directory.equals(dir.getPath());
        DirectoryVisit restore = returningTo;
        // Login can deliver the host's home listing before our explicit ReadDir reply.
        // Only the requested directory can restore the picker return position.
        if (restore != null && restore == initial.current && !restore.path.equals(dir.getPath())) {
            if (!separator.equals("\\") || !restore.path.equalsIgnoreCase(dir.getPath())) return;
        }
        boolean checkingAddress = addressReadError != null;
        if (checkingAddress) {
            String parent = parentDirectory(path.getText().toString(), separator);
            String reply = hostPath(dir.getPath());
            if (!(separator.equals("\\") ? reply.equalsIgnoreCase(parent) : reply.equals(parent))) return;
            FileEntry match = null;
            for (FileEntry item : dir.getEntriesList()) {
                if (item.getEntryTypeValue() < 4) continue;
                if (item.getName().equals(addressFile)) {
                    match = item;
                    break;
                }
                if (separator.equals("\\") && item.getName().equalsIgnoreCase(addressFile)) match = item;
            }
            if (match == null) {
                directoryFailed(addressReadError);
                return;
            }
            requestedHidden = showHidden || match.getIsHidden() || match.getName().startsWith(".");
            revealDirectory = dir.getPath();
            revealFile = match.getName();
            revealFilter = !changed && matchesName(match, query.toLowerCase(Locale.ROOT)) ? query : "";
        }
        addressFile = addressReadError = null;
        if (restore != null) {
            if (restoringQueueOrigin != null && restore == restoringQueueOrigin.current) {
                previousVisits.clear();
                previousVisits.addAll(restoringQueueOrigin.previous);
                nextVisits.clear();
                nextVisits.addAll(restoringQueueOrigin.forward);
            } else if (restore != initial.current) {
                boolean backward = previousVisits.peekLast() == restore;
                (backward ? previousVisits : nextVisits).removeLast();
                if (departure != null) (backward ? nextVisits : previousVisits).addLast(departure);
            }
            sortOrder = restore.order;
            query = restore.filter;
        } else if (changed) {
            query = "";
            if (departure != null) {
                if (previousVisits.size() == 64) previousVisits.removeFirst();
                previousVisits.addLast(departure);
                nextVisits.clear();
            }
        }
        departure = returningTo = null;
        showHidden = requestedHidden;
        directory = dir.getPath();
        if (initial.receiveDirectory == null && !choosingDestination && !directory.isEmpty()
                && (initial.path.isEmpty() ? !haveDirectory : directory.equalsIgnoreCase(initial.path))
                && !(separator.equals("\\") && directory.equals("/")))
            initial.receiveDirectory = directory;
        haveDirectory = true;
        listed.clear();
        for (FileEntry item : dir.getEntriesList()) {
            if (checkingAddress && !showHidden && item.getIsHidden()) continue;
            if (item.getEntryType() == FileType.DirDrive || validName(item.getName())) listed.add(item);
        }
        boolean revealing = directory.equals(revealDirectory)
                || (separator.equals("\\") && directory.equalsIgnoreCase(revealDirectory));
        if (revealing) {
            query = revealFilter;
            locatedFile = revealFile;
        } else if (changed) locatedFile = null;
        sortEntries();
        updateMatches(changed);
        finishDirectoryLoad();
        if (restore != null) {
            searchRow.setVisibility(restore.filterOpen ? android.view.View.VISIBLE : android.view.View.GONE);
            restore.position.restore(entries);
        }
        restoringQueueOrigin = null;
        if (restoreAfterLoad) {
            restoreQueueDirectory();
            return;
        }
        if (restore != null && restore == initial.current && (initial.reopenDownloadSelection || !initial.checkedDownloads.isEmpty())) {
            if (browser.getVisibility() == android.view.View.VISIBLE && (batch.isEnabled() || initial.reopenDownloadSelection)) selectDownloads();
            initial.checkedDownloads.clear();
            initial.reopenDownloadSelection = false;
        }
        if (revealing) {
            String name = revealFile;
            revealDirectory = revealFile = null;
            for (int index = 0; index < matches.size(); index++) {
                if (matches.get(index).getName().equals(name)) {
                    entries.setSelectionFromTop(index, 0);
                    return;
                }
            }
            ui.toolStatus("电脑目录中找不到原文件 · " + name);
        }
    }

    private void sortEntries() {
        Comparator<FileEntry> name = Comparator.comparing(FileEntry::getName, String.CASE_INSENSITIVE_ORDER);
        Comparator<FileEntry> order = name;
        if (sortOrder == 1) order = name.reversed();
        else if (sortOrder == 2) order = Comparator.comparingLong(FileEntry::getModifiedTime).reversed().thenComparing(name);
        else if (sortOrder == 3) order = Comparator.comparingLong(FileEntry::getSize).reversed().thenComparing(name);
        listed.sort(Comparator.comparing((FileEntry entry) -> entry.getEntryTypeValue() >= 4).thenComparing(order));
    }

    private void setSearchOpen(boolean open) {
        if (!open && searchRow.getVisibility() != android.view.View.VISIBLE) return;
        android.view.inputmethod.InputMethodManager keyboard =
                ui.getSystemService(android.view.inputmethod.InputMethodManager.class);
        if (open) {
            searchRow.setVisibility(android.view.View.VISIBLE);
            searchField.requestFocus();
            searchField.setSelection(searchField.length());
            keyboard.showSoftInput(searchField, android.view.inputmethod.InputMethodManager.SHOW_IMPLICIT);
        } else {
            keyboard.hideSoftInputFromWindow(searchField.getWindowToken(), 0);
            searchRow.setVisibility(android.view.View.GONE);
        }
    }

    private static boolean matchesName(FileEntry entry, String needle) {
        return needle.isEmpty() || entry.getName().toLowerCase(Locale.ROOT).contains(needle);
    }

    private void updateMatches(boolean resetScroll) {
        if (!searchField.getText().toString().trim().equals(query)) searchField.setText(query);
        matches.clear();
        String needle = query.toLowerCase(Locale.ROOT);
        for (FileEntry entry : listed)
            if ((!choosingDestination || entry.getEntryTypeValue() < 4) && matchesName(entry, needle))
                matches.add(entry);
        filter.setText(query.isEmpty() ? (choosingDestination ? "筛选文件夹" : "筛选文件") : "筛选 · " + matches.size());
        rows.notifyDataSetChanged();
        displayDirectoryState();
        if (resetScroll) entries.setSelection(0);
    }

    private String entryPath(FileEntry entry) {
        String name = entry.getName();
        if (entry.getEntryType() == FileType.DirDrive)
            return name.endsWith(separator) ? name : name + separator;
        return child(name);
    }

    private final class DirectoryRows extends BaseAdapter {
        public int getCount() { return matches.size(); }
        public FileEntry getItem(int position) { return matches.get(position); }
        public long getItemId(int position) { return position; }

        public android.view.View getView(int position, android.view.View recycled, android.view.ViewGroup parent) {
            FileEntry entry = getItem(position);
            boolean folder = entry.getEntryTypeValue() < 4;
            DirectoryRow row = recycled == null ? new DirectoryRow() : (DirectoryRow) recycled;
            row.bind(entry, folder);
            return row;
        }
    }

    private final class DirectoryRow extends LinearLayout {
        final TextView name = new TextView(ui);
        final TextView detail = new TextView(ui);
        final ImageView icon = new ImageView(ui);
        final ImageButton more = new ImageButton(ui);

        DirectoryRow() {
            super(ui);
            setGravity(android.view.Gravity.CENTER_VERTICAL);
            setPadding(ui.dp(12), 0, ui.dp(4), 0);
            setMinimumHeight(ui.dp(60));
            android.util.TypedValue ripple = new android.util.TypedValue();
            ui.getTheme().resolveAttribute(android.R.attr.selectableItemBackground, ripple, true);
            setBackgroundResource(ripple.resourceId);
            addView(icon, new LayoutParams(ui.dp(24), ui.dp(24)));
            LinearLayout labels = new LinearLayout(ui);
            labels.setOrientation(VERTICAL);
            labels.setPadding(ui.dp(12), ui.dp(4), ui.dp(4), ui.dp(4));
            addView(labels, new LayoutParams(0, -2, 1));
            name.setTextSize(16);
            name.setTextColor(0xff202936);
            name.setSingleLine();
            name.setEllipsize(android.text.TextUtils.TruncateAt.MIDDLE);
            labels.addView(name);
            detail.setTextSize(13);
            detail.setTextColor(0xff536273);
            labels.addView(detail);
            more.setImageResource(R.drawable.device_tool_more);
            more.setColorFilter(0xff536273);
            more.setPadding(ui.dp(13), ui.dp(13), ui.dp(13), ui.dp(13));
            more.setScaleType(ImageView.ScaleType.FIT_CENTER);
            more.setBackgroundResource(ripple.resourceId);
            addView(more, new LayoutParams(ui.dp(48), ui.dp(48)));
        }

        @Override
        protected void onMeasure(int width, int height) {
            int minimum = ui.dp(MeasureSpec.getSize(width) >= ui.dp(640) ? 48 : 60);
            if (getMinimumHeight() != minimum) setMinimumHeight(minimum);
            super.onMeasure(width, height);
        }

        void bind(FileEntry entry, boolean folder) {
            boolean drive = entry.getEntryType() == FileType.DirDrive;
            name.setText(entry.getName());
            boolean located = entry.getName().equals(locatedFile);
            name.setTextColor(located ? 0xff275edf : 0xff202936);
            String description = folder ? (drive ? "磁盘" : "文件夹")
                    : android.text.format.Formatter.formatShortFileSize(ui, entry.getSize())
                            + (Build.VERSION.SDK_INT >= 29 ? " · 点按保存到手机下载目录" : " · 点按下载");
            detail.setText(located ? "已定位 · " + description : description);
            icon.setImageResource(folder ? R.drawable.device_tool_files : android.R.drawable.stat_sys_download);
            icon.setColorFilter(folder ? 0xff275edf : 0xff536273);
            setOnClickListener(v -> {
                if (folder) browse(entryPath(entry));
                else download(entryPath(entry), entry, false);
            });
            boolean canManage = !drive && !choosingDestination;
            more.setVisibility(canManage ? VISIBLE : GONE);
            more.setContentDescription(entry.getName() + " · 更多操作");
            more.setOnClickListener(v -> showEntryDetails(entry));
            setOnLongClickListener(!canManage ? null : v -> {
                showEntryDetails(entry);
                return true;
            });
            setLongClickable(canManage);
        }
    }

    private static final java.util.regex.Pattern WINDOWS_DEVICE_NAME =
            java.util.regex.Pattern.compile("(?i)(CON|PRN|AUX|NUL|(?:COM|LPT)[1-9¹²³]) *");

    static String destinationNameError(String name, boolean windows) {
        if (!validName(name)) return "文件名无效";
        if (!windows) return null;
        if (name.endsWith(" ") || name.endsWith(".")) return "Windows 文件名末尾不能是空格或句点";
        for (int i = 0; i < name.length(); i++) {
            char c = name.charAt(i);
            if (c < 32) return "Windows 文件名不能包含控制字符";
            if ("<>:\"|?*".indexOf(c) >= 0) return "Windows 文件名不能包含「" + c + "」";
        }
        int dot = name.indexOf('.');
        String stem = dot < 0 ? name : name.substring(0, dot);
        if (WINDOWS_DEVICE_NAME.matcher(stem).matches())
            return "这是 Windows 保留的设备名称";
        return null;
    }

    static boolean validName(String name) {
        return name != null && !name.isEmpty()
                && !name.equals(".")
                && !name.equals("..")
                && !name.contains("/")
                && !name.contains("\\")
                && !name.contains("\u0000");
    }

    private void download(String full, FileEntry entry, boolean chooseSaveLocation) {
        if (!available()) return;
        startDownload(full, entry, null, null, chooseSaveLocation);
    }

    private final class DownloadChoice extends LinearLayout implements Checkable {
        final CheckBox mark = new CheckBox(ui);
        final TextView name = new TextView(ui);
        final TextView size = new TextView(ui);

        DownloadChoice() {
            super(ui);
            setGravity(android.view.Gravity.CENTER_VERTICAL);
            setMinimumHeight(ui.dp(48));
            setPadding(ui.dp(8), 0, ui.dp(12), 0);
            mark.setClickable(false);
            mark.setFocusable(false);
            for (android.view.View child : new android.view.View[]{mark, name, size})
                child.setImportantForAccessibility(IMPORTANT_FOR_ACCESSIBILITY_NO);
            addView(mark);
            name.setTextSize(16);
            name.setTextColor(0xff202936);
            name.setBreakStrategy(android.graphics.text.LineBreaker.BREAK_STRATEGY_SIMPLE);
            name.setHyphenationFrequency(android.text.Layout.HYPHENATION_FREQUENCY_NONE);
            name.setPaddingRelative(0, ui.dp(4), 0, ui.dp(4));
            addView(name, new LayoutParams(0, -2, 1));
            size.setTextSize(13);
            size.setTextColor(0xff536273);
            size.setPaddingRelative(ui.dp(8), 0, 0, 0);
            addView(size);
        }

        void bind(FileEntry entry) {
            name.setText(entry.getName());
            size.setText(android.text.format.Formatter.formatShortFileSize(ui, entry.getSize()));
            setContentDescription(entry.getName() + " · " + size.getText());
        }

        @Override public void setChecked(boolean checked) { mark.setChecked(checked); }
        @Override public boolean isChecked() { return mark.isChecked(); }
        @Override public void toggle() { setChecked(!isChecked()); }

        @Override public void onInitializeAccessibilityNodeInfo(android.view.accessibility.AccessibilityNodeInfo info) {
            super.onInitializeAccessibilityNodeInfo(info);
            info.setClassName(CheckBox.class.getName());
            info.setCheckable(true);
            info.setChecked(isChecked());
        }
    }

    private void selectDownloads() {
        if (!available()) return;
        List<FileEntry> candidates = new ArrayList<>();
        for (FileEntry e : listed)
            if (e.getEntryTypeValue() >= 4 && validName(e.getName())) candidates.add(e);
        FileLocation destination = location(directory);
        LinearLayout page = openRecordPage("选择要下载的文件");
        android.view.View title = page.getChildAt(0);
        TextView source = new TextView(ui);
        source.setText("电脑目录  " + directory);
        source.setSingleLine();
        source.setEllipsize(android.text.TextUtils.TruncateAt.MIDDLE);
        source.setTextColor(0xff536273);
        LinearLayout scope = new LinearLayout(ui);
        scope.setGravity(android.view.Gravity.CENTER_VERTICAL);
        page.addView(scope);
        scope.addView(source, new LinearLayout.LayoutParams(0, -2, 1));
        CheckBox selectedOnly = new CheckBox(ui);
        selectedOnly.setText("只看已选");
        scope.addView(selectedOnly);

        EditText search = new EditText(ui);
        search.setSingleLine();
        search.setHint("按文件名筛选");
        boolean restoring = initial.reopenDownloadSelection || !initial.checkedDownloads.isEmpty();
        search.setText(restoring ? initial.downloadFilter : query);
        page.setFocusableInTouchMode(true);
        page.requestFocus();
        LinearLayout picker = new LinearLayout(ui);
        picker.setOrientation(LinearLayout.VERTICAL);
        page.addView(picker, new LinearLayout.LayoutParams(-1, 0, 1));
        LinearLayout filterBar = new LinearLayout(ui);
        picker.addView(filterBar);
        filterBar.addView(search, new LinearLayout.LayoutParams(0, -2, 1));
        Button clearFilter = ui.button("清除", () -> {
            search.setText("");
            search.requestFocus();
        });
        filterBar.addView(clearFilter);
        ListView list = new ListView(ui);
        list.setChoiceMode(ListView.CHOICE_MODE_MULTIPLE);
        ArrayAdapter<FileEntry> rows = new ArrayAdapter<FileEntry>(ui, 0) {
            @Override public android.view.View getView(int position, android.view.View recycled,
                                                       android.view.ViewGroup parent) {
                DownloadChoice row = recycled == null ? new DownloadChoice() : (DownloadChoice) recycled;
                row.bind(getItem(position));
                return row;
            }
        };
        list.setAdapter(rows);
        FrameLayout results = new FrameLayout(ui);
        picker.addView(results, new LinearLayout.LayoutParams(-1, 0, 1));
        results.addView(list);
        TextView noMatches = new TextView(ui);
        noMatches.setText("没有匹配的文件");
        noMatches.setGravity(android.view.Gravity.CENTER);
        results.addView(noMatches);
        list.setEmptyView(noMatches);
        Set<String> checked = new HashSet<>();
        for (FileEntry entry : candidates)
            if (initial.checkedDownloads.contains(entry.getName())) checked.add(entry.getName());

        LinearLayout actions = new LinearLayout(ui);
        page.addView(actions);
        Button all = new Button(ui);
        boolean publicDownloads = Build.VERSION.SDK_INT >= 29;
        Runnable rememberPicker = () -> {
            destination.downloadFilter = search.getText().toString();
            destination.reviewSelectedDownloads = selectedOnly.isChecked();
            if (selectedOnly.isChecked()) destination.reviewPosition = new FileLocation.ListPosition(list);
            else destination.downloadPosition = new FileLocation.ListPosition(list);
        };
        downloadDraft = () -> {
            rememberPicker.run();
            destination.reopenDownloadSelection = true;
            destination.checkedDownloads.clear();
            destination.checkedDownloads.addAll(checked);
            return destination;
        };
        Runnable collect = () -> {
            rememberPicker.run();
            destination.downloads.clear();
            for (FileEntry entry : candidates)
                if (checked.contains(entry.getName())) destination.downloads.add(entry);
        };
        Button save = ui.button("选择保存目录", () -> {
            collect.run();
            if (!destination.downloads.isEmpty()) ui.chooseDownloadFolder(destination);
        });
        Button download = ui.button("下载到手机", () -> {
            if (!available()) return;
            collect.run();
            if (destination.downloads.isEmpty()) return;
            downloadBatch = destination;
            batchTotal = destination.downloads.size();
            batchSaved = 0;
            showBrowser(true);
            showQueue();
            nextTransfer();
        });
        TextView summary = new TextView(ui);
        if (publicDownloads) page.addView(summary, page.indexOfChild(actions));
        FileFilterLayout.arrange(picker, filterBar, search, results, title, scope, actions, summary);
        class Selection {
            long bytes;

            void reload() {
                list.clearChoices();
                rows.setNotifyOnChange(false);
                rows.clear();
                String needle = search.getText().toString().trim().toLowerCase(Locale.ROOT);
                for (FileEntry entry : candidates) {
                    boolean include = selectedOnly.isChecked() ? checked.contains(entry.getName()) : matchesName(entry, needle);
                    if (!include) continue;
                    rows.add(entry);
                }
                rows.notifyDataSetChanged();
                for (int i = 0; i < rows.getCount(); i++)
                    if (checked.contains(rows.getItem(i).getName())) list.setItemChecked(i, true);
                update();
            }

            void update() {
                int count = checked.size();
                selectedOnly.setEnabled(count > 0);
                all.setVisibility(selectedOnly.isChecked() ? android.view.View.GONE : android.view.View.VISIBLE);
                boolean filtered = !search.getText().toString().trim().isEmpty();
                clearFilter.setVisibility(search.length() == 0 ? android.view.View.GONE : android.view.View.VISIBLE);
                boolean everyVisible = rows.getCount() > 0 && list.getCheckedItemCount() == rows.getCount();
                all.setEnabled(rows.getCount() > 0);
                all.setText(filtered ? (everyVisible ? "取消选中匹配项" : "全选匹配项") : (everyVisible ? "取消全选" : "全选"));
                String size = android.text.format.Formatter.formatShortFileSize(ui, bytes);
                if (publicDownloads) {
                    summary.setText("已选 " + count + " 项 · " + size + "   保存到 " + DOWNLOAD_DIRECTORY);
                    download.setEnabled(count > 0);
                } else save.setText(count == 0 ? "选择保存目录 · 0" : "选择保存目录 · " + count + "项 · " + size);
                save.setEnabled(count > 0);
            }
        }
        Selection selection = new Selection();
        for (FileEntry entry : candidates)
            if (checked.contains(entry.getName())) selection.bytes += entry.getSize();
        selectedOnly.setOnCheckedChangeListener((button, enabled) -> {
            if (enabled) {
                destination.downloadPosition = new FileLocation.ListPosition(list);
                ui.getSystemService(android.view.inputmethod.InputMethodManager.class)
                        .hideSoftInputFromWindow(search.getWindowToken(), 0);
            }
            filterBar.setVisibility(enabled ? android.view.View.GONE : android.view.View.VISIBLE);
            selection.reload();
            if (!enabled && destination.downloadPosition != null) {
                FileLocation.ListPosition previous = destination.downloadPosition;
                // ListView reconciles checked rows during layout and can override an earlier scroll.
                list.getViewTreeObserver().addOnPreDrawListener(new android.view.ViewTreeObserver.OnPreDrawListener() {
                    public boolean onPreDraw() {
                        list.getViewTreeObserver().removeOnPreDrawListener(this);
                        if (selectedOnly.isChecked() || list.getCount() == 0) return true;
                        previous.restore(list);
                        return false;
                    }
                });
            } else list.setSelection(0);
        });
        all.setOnClickListener(v -> {
            boolean select = list.getCheckedItemCount() != rows.getCount();
            for (int i = 0; i < rows.getCount(); i++) {
                FileEntry entry = rows.getItem(i);
                if (select && checked.add(entry.getName())) selection.bytes += entry.getSize();
                if (!select && checked.remove(entry.getName())) selection.bytes -= entry.getSize();
            }
            selection.reload();
        });
        list.setOnItemClickListener((parent, view, position, id) -> {
            FileEntry entry = rows.getItem(position);
            if (list.isItemChecked(position)) {
                checked.add(entry.getName());
                selection.bytes += entry.getSize();
            } else {
                checked.remove(entry.getName());
                selection.bytes -= entry.getSize();
            }
            if (selectedOnly.isChecked() && checked.isEmpty()) selectedOnly.setChecked(false);
            else if (selectedOnly.isChecked()) selection.reload();
            else selection.update();
        });
        actions.addView(all, new LinearLayout.LayoutParams(-2, -2));
        actions.addView(save, new LinearLayout.LayoutParams(0, -2, 1));
        if (publicDownloads) actions.addView(download, new LinearLayout.LayoutParams(0, -2, 1));
        search.addTextChangedListener(new android.text.TextWatcher() {
            public void beforeTextChanged(CharSequence s, int start, int count, int after) {}
            public void onTextChanged(CharSequence s, int start, int before, int count) {
                selection.reload();
                list.setSelection(0);
            }
            public void afterTextChanged(android.text.Editable s) {}
        });
        if (restoring && initial.reviewSelectedDownloads && !checked.isEmpty()) selectedOnly.setChecked(true);
        else selection.reload();
        if (restoring) {
            destination.downloadPosition = initial.downloadPosition;
            FileLocation.ListPosition position = selectedOnly.isChecked() ? initial.reviewPosition : initial.downloadPosition;
            if (position != null) position.restore(list);
        }
    }

    private void startDownload(String full, FileEntry entry, FileLocation batchLocation, DownloadPart previous, boolean chooseSaveLocation) {
        Transfer j = new Transfer(next.incrementAndGet(), entry.getName(), false);
        singleDownload = batchLocation == null;
        j.batchLocation = batchLocation;
        j.chooseSaveLocation = chooseSaveLocation;
        j.part = previous == null ? new DownloadPart() : previous;
        j.download = entry;
        j.remotePath = full;
        j.size = entry.getSize();
        job = j;
        renderQueue();
        ui.toolStatus("正在接收 " + j.name);
        task(
                () -> {
                    if (j.stopped) return;
                    if (j.part.file == null) j.part.file = File.createTempFile("download-", ".part", ui.getCacheDir());
                    if (!j.beginRequest(() -> job == j && !closed)) return;
                    action(
                            FileAction.newBuilder()
                                    .setSend(
                                            FileTransferSendRequest.newBuilder()
                                                    .setId(j.id)
                                                    .setPath(full)));
                });
    }

    private void readSelections(List<Uri> sources, int generation) {
        List<Map.Entry<Uri, String>> selected = new ArrayList<>();
        Map<Transfer, String> failed = new LinkedHashMap<>();
        for (int index = 0; index < sources.size(); index++) {
            if (closed) return;
            Uri uri = sources.get(index);
            String reason;
            try (Cursor c = ui.getContentResolver().query(
                    uri, new String[] {OpenableColumns.DISPLAY_NAME}, null, null, null)) {
                String name = c != null && c.moveToFirst() ? c.getString(0) : null;
                reason = name == null ? "无法读取文件名" : destinationNameError(name, separator.equals("\\"));
                if (reason == null) {
                    selected.add(new AbstractMap.SimpleImmutableEntry<>(uri, name));
                    continue;
                }
            } catch (SecurityException denied) {
                reason = "文件读取权限已失效";
            } catch (RuntimeException unavailable) {
                reason = "文件提供方不可用";
            }
            String label = uri.getLastPathSegment();
            if (label != null) label = label.substring(label.lastIndexOf('/') + 1);
            if (!validName(label)) label = "所选文件 " + (index + 1);
            Transfer item = new Transfer(next.incrementAndGet(), label, true);
            item.uploadSource = uri;
            item.needsUploadName = true;
            failed.put(item, label + " · " + reason);
        }
        ui.runOnUiThread(() -> {
            if (closed || !readingSelections || generation != selectionGeneration) return;
            for (Map.Entry<Transfer, String> failure : failed.entrySet())
                recordFailure(failure.getKey(), failure.getValue());
            initial.selections.clear();
            readingSelections = false;
            waiting.addAll(selected);
            nextTransfer();
        });
    }

    private void nextTransfer() {
        if (closed) return;
        if (paused) {
            renderQueue();
            return;
        }
        if (job == null && retry != null) {
            Transfer item = retry;
            retry = null;
            startDownload(item.remotePath, item.download, item.batchLocation, item.preservePart ? item.part : null, item.chooseSaveLocation);
            return;
        }
        if (job == null && !downloadBatch.downloads.isEmpty()) {
            FileEntry entry = downloadBatch.downloads.removeFirst();
            String source = downloadBatch.path;
            String prefix = source.endsWith(separator) || source.endsWith("/") ? source : source + separator;
            startDownload(prefix + entry.getName(), entry, downloadBatch, null, false);
            return;
        }
        if (job == null && !waiting.isEmpty()) {
            Map.Entry<Uri, String> item = waiting.removeFirst();
            Uri uri = item.getKey();
            String dest = initial.path;
            Transfer j = new Transfer(next.incrementAndGet(), item.getValue(), true);
            j.uploadSource = uri;
            unconfirmedUpload = j;
            job = j;
            ui.toolStatus("正在准备 " + j.name);
            task(
                    () -> {
                        if (j.stopped) return;
                        j.temp = File.createTempFile("upload-", ".part", ui.getCacheDir());
                        java.security.MessageDigest hash = uploadOffsets
                                ? java.security.MessageDigest.getInstance("SHA-256") : null;
                        try (InputStream in = ui.getContentResolver().openInputStream(uri);
                                OutputStream out = new FileOutputStream(j.temp)) {
                            if (in == null) throw new IOException("无法读取所选文件");
                            copy(hash == null ? in : new java.security.DigestInputStream(in, hash), out, j);
                            if (!uploadReady(j)) return;
                        }
                        j.size = j.temp.length();
                        prepareUploadVersion(j, dest, hash);
                        FileEntry file =
                                FileEntry.newBuilder()
                                        .setEntryType(FileType.File)
                                        .setName(j.name)
                                        .setSize(j.size)
                                        .setModifiedTime(j.uploadModified)
                                        .build();
                        if (!j.beginRequest(() -> job == j && !closed)) return;
                        action(
                                FileAction.newBuilder()
                                        .setReceive(
                                                FileTransferReceiveRequest.newBuilder()
                                                        .setId(j.id)
                                                        .setPath(dest)
                                                        .addFiles(file)
                                                        .setTotalSize(j.size)));
                        if (!uploadReady(j)) return;
                        response(
                                FileResponse.newBuilder()
                                        .setDigest(
                                                FileTransferDigest.newBuilder()
                                                        .setId(j.id)
                                                        .setFileSize(j.size)
                                                        .setIsResume(j.resumeUpload)
                                                        .setLastModified(j.uploadModified)));
                    });
        }
        renderQueue();
    }

    private void copy(InputStream in, OutputStream out, Transfer j) throws IOException {
        if (in == null || out == null) throw new IOException("无法访问所选文件");
        byte[] buffer = new byte[65536];
        int n;
        while ((n = in.read(buffer)) != -1) {
            if (closed) throw new IOException("会话已断开");
            if (j.stopped || (j.upload && !uploadReady(j))) return;
            out.write(buffer, 0, n);
        }
    }

    private boolean uploadReady(Transfer j) throws InterruptedIOException {
        return j.awaitReady(() -> job == j && !closed);
    }

    private void prepareUploadVersion(Transfer j, String directory, java.security.MessageDigest hash) {
        long now = System.currentTimeMillis() / 1000;
        j.uploadModified = now;
        if (hash == null) return;
        String fingerprint = Base64.getEncoder().encodeToString(hash.digest());
        String path = hostPath(directory);
        String scope = new org.json.JSONArray().put(history.key).put(path).put(j.name).toString();
        j.recoveryKey = Base64.getEncoder().encodeToString(hash.digest(
                scope.getBytes(java.nio.charset.StandardCharsets.UTF_8)));
        String previous = uploadRecovery.getString(j.recoveryKey, "");
        int split = previous.lastIndexOf(':');
        if (split > 0) {
            try {
                long timestamp = Long.parseLong(previous.substring(split + 1));
                // The host identifies the staged version by size and whole seconds.
                // Distinguish a same-size edit even when both selections occur in one second.
                if (timestamp > now - TimeUnit.DAYS.toSeconds(2) && timestamp < now + TimeUnit.DAYS.toSeconds(1)) {
                    j.resumeUpload = fingerprint.equals(previous.substring(0, split));
                    j.uploadModified = j.resumeUpload ? timestamp : Math.max(now, timestamp + 1);
                }
            } catch (NumberFormatException ignored) {}
        }
        j.recoveryValue = fingerprint + ":" + j.uploadModified;
        uploadRecovery.edit().putString(j.recoveryKey, j.recoveryValue).apply();
    }

    static long resumeOffset(FileTransferDigest digest, long size, long modified, boolean matchingSource) {
        long offset = digest.getTransferredSize();
        if (!matchingSource || !digest.getIsIdentical() || digest.getFileNum() != 0
                || digest.getLastModified() != modified || digest.getFileSize() != size
                || offset <= 0 || offset > size || offset > 0xffffffffL) return 0;
        return offset;
    }

    private void confirmUpload(Transfer j, long offset) {
        task(() -> {
            if (!uploadReady(j)) return;
            action(FileAction.newBuilder().setSendConfirm(FileTransferSendConfirmRequest.newBuilder()
                    .setId(j.id).setOffsetBlk((int) offset)));
            upload(j, false, offset);
        });
    }

    private void forgetUpload(Transfer j) {
        if (j.recoveryValue != null && j.recoveryValue.equals(uploadRecovery.getString(j.recoveryKey, "")))
            uploadRecovery.edit().remove(j.recoveryKey).apply();
    }

    private void upload(Transfer j, boolean skip, long offset) {
        if (j.sending) return;
        j.sending = true;
        task(
                () -> {
                    if (j.stopped) return;
                    if (!skip) {
                        try (FileInputStream in = new FileInputStream(j.temp)) {
                            in.getChannel().position(offset);
                            j.received = offset;
                            byte[] buffer = new byte[65536];
                            int n;
                            while ((n = in.read(buffer)) != -1) {
                                if (!uploadReady(j)) return;
                                block(j.id, ByteString.copyFrom(buffer, 0, n));
                                progress(j, n);
                            }
                            if (!uploadReady(j)) return;
                            block(j.id, ByteString.EMPTY);
                        }
                    }
                    if (!uploadReady(j)) return;
                    response(
                            FileResponse.newBuilder()
                                    .setDone(
                                            FileTransferDone.newBuilder()
                                                    .setId(j.id)
                                                    .setFileNum(1)));
                });
    }

    private void block(int id, ByteString bytes) throws IOException {
        response(
                FileResponse.newBuilder()
                        .setBlock(FileTransferBlock.newBuilder().setId(id).setData(bytes)));
    }

    public void handle(Message msg) throws Exception {
        Transfer j = job;
        if (msg.hasFileAction() && msg.getFileAction().hasSendConfirm()) {
            FileTransferSendConfirmRequest c = msg.getFileAction().getSendConfirm();
            if (j != null && j.upload && c.getId() == j.id) upload(j, c.getSkip(), 0);
            return;
        }
        if (!msg.hasFileResponse()) return;
        FileResponse r = msg.getFileResponse();
        if (r.hasDir() && r.getDir().getId() == 0) {
            ui.runOnUiThread(() -> list(r.getDir()));
            return;
        }
        if (r.hasError()) {
            if (j != null && r.getError().getId() == j.id) failTransfer(j, r.getError().getError());
            else if (r.getError().getId() == 0) ui.runOnUiThread(() -> directoryReadError(r.getError().getError()));
            else ui.toolStatus(r.getError().getError());
            return;
        }
        if (r.hasDone() && (j == null || r.getDone().getId() != j.id)) {
            ui.runOnUiThread(() -> {
                if (closed) return;
                if (r.getDone().getId() == editId && onEditDone != null) {
                    Runnable locate = onEditDone;
                    onEditDone = null;
                    locate.run();
                } else refreshDirectory();
            });
            return;
        }
        if (j == null) return;
        if (r.hasDigest() && r.getDigest().getId() == j.id) {
            if (!j.upload) {
                synchronized (j) {
                    if (j.stopped || j.out != null) return;
                    FileTransferDigest digest = r.getDigest();
                    long offset;
                    try {
                        if (digest.getFileNum() != 0) throw new IOException("文件序号无效");
                        offset = openDownload(j, digest.getFileSize(), digest.getLastModified());
                    } catch (IOException error) {
                        cancel(j, false, error.getMessage());
                        return;
                    }
                    action(FileAction.newBuilder().setSendConfirm(FileTransferSendConfirmRequest.newBuilder()
                            .setId(j.id).setOffsetBlk((int) offset)));
                }
            } else {
                FileTransferDigest digest = r.getDigest();
                long offset = resumeOffset(digest, j.size, j.uploadModified, j.resumeUpload);
                ui.runOnUiThread(() -> {
                    if (closed || job != j || j.stopped) return;
                    AlertDialog.Builder confirm = new AlertDialog.Builder(ui)
                            .setNegativeButton("取消", (d, w) -> task(() -> cancel(j, true, null)))
                            .setOnCancelListener(d -> task(() -> cancel(j, true, null)));
                    if (offset > 0) {
                        confirm.setMessage("主机已收到 " + offset + " / " + j.size + " 字节。继续发送 " + j.name + "？完成后将覆盖目标目录中已有的同名文件。")
                                .setPositiveButton("继续发送", (d, w) -> confirmUpload(j, offset))
                                .setNeutralButton("从头发送", (d, w) -> confirmUpload(j, 0));
                    } else {
                        confirm.setMessage("远端已存在 " + j.name + "，覆盖此文件？")
                                .setPositiveButton("覆盖", (d, w) -> confirmUpload(j, 0));
                    }
                    AlertDialog prompt = confirm.create();
                    if (uploadPrompt != null) uploadPrompt.dismiss();
                    uploadPrompt = prompt;
                    prompt.setOnDismissListener(d -> {
                        if (uploadPrompt == prompt) uploadPrompt = null;
                    });
                    prompt.show();
                });
            }
        } else if (!j.upload && r.hasBlock() && r.getBlock().getId() == j.id) {
            try {
                synchronized (j) {
                    if (j.stopped || j.finishing) return;
                    if (j.out == null) openDownload(j, j.size, 0);
                    progress(j, writeDownloadBlock(j.out, r.getBlock(), j.size, j.received));
                }
            } catch (IOException error) {
                // Drop this staged file and let the existing queue advance after Cancel.
                cancel(j, false, error.getMessage());
            }
        } else if (r.hasDone() && r.getDone().getId() == j.id) {
            synchronized (j) {
                if (j.stopped || j.finishing) return;
                j.finishing = true;
            }
            if (j.upload) {
                forgetUpload(j);
                history.recordSent(j.name, j.size, initial.path);
                ui.runOnUiThread(() -> {
                    uploaded++;
                    if (unconfirmedUpload == j) unconfirmedUpload = null;
                });
                finish(j, "上传完成 · " + j.name);
                refreshDirectory();
                return;
            }
            try {
                if (j.out == null) openDownload(j, j.size, 0);
                j.out.close();
                j.out = null;
            } catch (IOException error) {
                failTransfer(j, error.getMessage());
                return;
            }
            if (j.received != j.size) {
                failTransfer(j, "接收长度不完整");
                return;
            }
            Uri folder = j.batchLocation == null ? null : j.batchLocation.downloadFolder;
            if (folder != null) {
                try {
                    Uri saved = saveInFolder(j, folder);
                    String savedName = history.recordReceived(j.name, j.size, saved, folder);
                    recordDownloadSave(j);
                    finish(j, "已保存 · " + savedName);
                } catch (IOException | RuntimeException e) {
                    failTransfer(j, e.getMessage());
                }
                return;
            }
            if (!j.chooseSaveLocation && Build.VERSION.SDK_INT >= 29) {
                Uri saved;
                try {
                    saved = saveInDownloads(j);
                } catch (IOException | RuntimeException failure) {
                    if (closed) throw failure;
                    if (j.batchLocation != null) {
                        failTransfer(j, "无法写入手机下载目录");
                        return;
                    }
                    saved = null;
                    ui.toolStatus("无法写入手机下载目录，请选择保存位置");
                }
                if (saved != null) {
                    String savedName = history.recordReceived(j.name, j.size, saved, null);
                    recordDownloadSave(j);
                    finish(j, "已保存到 " + DOWNLOAD_DIRECTORY + " · " + savedName);
                    return;
                }
            }
            File completed = j.part.file;
            j.part.file = null;
            job = null;
            ui.runOnUiThread(() -> {
                renderQueue();
                ui.saveDownload(completed, j.name, history,
                        location(directory));
            });
        }
    }

    static int writeDownloadBlock(OutputStream out, FileTransferBlock block, long size, long received)
            throws IOException {
        if (block.getFileNum() != 0) throw new IOException("文件序号无效");
        byte[] bytes = ToolData.decode(block.getData(), block.getCompressed());
        if (received < 0 || received > size || bytes.length > size - received)
            throw new IOException("远端文件已改变");
        out.write(bytes);
        return bytes.length;
    }

    private long openDownload(Transfer j, long size, long modified) throws IOException {
        if (size < 0 || j.part.file == null) throw new IOException("文件大小或临时文件无效");
        if (downloadOffsets && modified > 0) {
            File slot = DownloadCheckpoints.slot(ui.getCacheDir(), history.key, j.remotePath, size, modified);
            if (j.part.file.length() == 0 && DownloadCheckpoints.claim(slot, j.part.file, size)) {
                j.part.size = size;
                j.part.modified = modified;
                ui.toolStatus("已恢复下载 · " + j.name + " · " + j.part.file.length() + " 字节");
            }
            j.part.checkpoint = slot;
        } else {
            j.part.checkpoint = null;
        }
        long length = j.part.file.length();
        boolean resume = downloadOffsets && modified > 0 && modified == j.part.modified
                && size == j.part.size && length > 0 && length <= size && length <= 0xffffffffL;
        j.out = new BufferedOutputStream(new FileOutputStream(j.part.file, resume));
        j.received = resume ? length : 0;
        j.size = j.part.size = size;
        j.part.modified = modified;
        return j.received;
    }

    private String downloadMime(String name) {
        int dot = name.lastIndexOf('.');
        String extension = dot < 0 ? "" : name.substring(dot + 1).toLowerCase(Locale.ROOT);
        String mime = android.webkit.MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension);
        return mime == null ? "application/octet-stream" : mime;
    }

    @android.annotation.TargetApi(29)
    private Uri saveInDownloads(Transfer j) throws IOException {
        android.content.ContentResolver resolver = ui.getContentResolver();
        ContentValues values = new ContentValues();
        values.put(MediaStore.Downloads.DISPLAY_NAME, j.name);
        values.put(MediaStore.Downloads.MIME_TYPE, downloadMime(j.name));
        values.put(MediaStore.Downloads.RELATIVE_PATH, DOWNLOAD_DIRECTORY);
        values.put(MediaStore.Downloads.IS_PENDING, 1);
        Uri file = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values);
        if (file == null) throw new IOException("无法创建下载文件");
        try {
            try (InputStream input = new FileInputStream(j.part.file);
                    OutputStream output = resolver.openOutputStream(file)) {
                if (output == null) throw new IOException("无法写入下载文件");
                copy(input, output, j);
            }
            values.clear();
            values.put(MediaStore.Downloads.IS_PENDING, 0);
            if (resolver.update(file, values, null, null) != 1) throw new IOException("无法发布下载文件");
            return file;
        } catch (IOException | RuntimeException failure) {
            try { resolver.delete(file, null, null); }
            catch (RuntimeException cleanup) { failure.addSuppressed(cleanup); }
            throw failure;
        }
    }

    private Uri saveInFolder(Transfer j, Uri folder) throws IOException {
        android.content.ContentResolver resolver = ui.getContentResolver();
        Uri parent = DocumentsContract.buildDocumentUriUsingTree(folder, DocumentsContract.getTreeDocumentId(folder));
        Uri file = DocumentsContract.createDocument(resolver, parent, downloadMime(j.name), j.name);
        if (file == null) throw new IOException("无法创建文件");
        try {
            try (OutputStream output = resolver.openOutputStream(file, "w");
                    InputStream input = new FileInputStream(j.part.file)) {
                if (output == null) throw new IOException("无法写入文件");
                copy(input, output, j);
            }
        } catch (IOException | RuntimeException failure) {
            try { DocumentsContract.deleteDocument(resolver, file); }
            catch (IOException | RuntimeException cleanup) { failure.addSuppressed(cleanup); }
            throw failure;
        }
        return file;
    }

    private void progress(Transfer j, int bytes) {
        j.received += bytes;
        long now = android.os.SystemClock.elapsedRealtime();
        if (now < j.nextProgress || j.size <= 0) return;
        j.nextProgress = now + 300;
        ui.runOnUiThread(this::renderQueue);
        long percent = Math.round(100.0 * j.received / j.size);
        ui.toolStatus((j.upload ? "正在发送 " : "正在接收 ") + j.name + " · " + percent + "%");
    }

    private void recordDownloadSave(Transfer j) {
        ui.runOnUiThread(() -> {
            received++;
            if (j.batchLocation == downloadBatch) batchSaved++;
        });
    }

    private void finish(Transfer j, String status) {
        j.discard();
        synchronized (j) {
            if (job == j) job = null;
            j.setUploadPaused(false);
        }
        if (!j.stopped) ui.toolStatus(status);
        ui.runOnUiThread(this::nextTransfer);
    }

    private void failTransfer(Transfer j, String reason) {
        if (j.stopped) return;
        String detail = j.name + " · " + (reason == null || reason.trim().isEmpty() ? "未知错误" : reason);
        ui.runOnUiThread(() -> recordFailure(j, detail));
        finish(j, "传输失败 · " + detail);
    }

    private void recordFailure(Transfer item, String detail) {
        if (closed || transferFailures.putIfAbsent(item, detail) != null) return;
        if (unconfirmedUpload == item) unconfirmedUpload = null;
        if (queueContents != null) addFailedRow(item, detail);
    }

    private void cancel(Transfer j, boolean userCanceled, String reason) {
        if (j != null && job == j && !j.stopped) {
            try {
                if (j.takeCancellation())
                    action(FileAction.newBuilder().setCancel(FileTransferCancel.newBuilder().setId(j.id)));
            } catch (Exception ignored) {
            }
            if (userCanceled) {
                ui.runOnUiThread(() -> {
                    if (unconfirmedUpload == j) unconfirmedUpload = null;
                });
                forgetUpload(j);
                finish(j, "传输已取消");
            } else {
                failTransfer(j, reason);
            }
        }
    }

    private void keepInterrupted(Transfer j) {
        synchronized (j) {
            DownloadPart part = j.part;
            if (part == null || part.checkpoint == null || part.file == null || j.finishing) {
                j.preservePart = false;
                j.discard();
                return;
            }
            boolean receiving = j.out != null;
            j.preservePart = true;
            j.discard();
            long length = part.file.length();
            if (part.modified > 0 && length > 0 && (!receiving || length == j.received) && length <= part.size && length <= 0xffffffffL)
                DownloadCheckpoints.store(part.file, part.checkpoint);
            part.file.delete();
        }
    }

    public void close() {
        closed = true;
        Transfer current = job;
        if (current != null) current.setUploadPaused(false);

        ui.runOnUiThread(() -> {
            if (exitPrompt != null) exitPrompt.dismiss();
            if (uploadPrompt != null) uploadPrompt.dismiss();
            if (files.isShutdown()) return;
            Transfer interrupted = job != null ? job : retry;
            if (interrupted != null) files.execute(() -> keepInterrupted(interrupted));
            files.shutdown();
        });
    }
}
