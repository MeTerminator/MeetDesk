package com.meetdesk.mobile;

import hbb.MessageOuterClass.DisplayInfo;
import hbb.MessageOuterClass.Message;
import hbb.MessageOuterClass.PeerInfo;
import hbb.MessageOuterClass.SwitchDisplay;
import org.json.JSONObject;
import java.io.IOException;
import java.util.HashMap;
import java.util.HashSet;
import java.util.Map;
import java.util.Set;

/** Pin a receiver to the one newly created, grant-owned display. Never guess an index. */
final class WirelessDisplay {
    static final class Invitation {
        final String id, device, name, platform;

        Invitation(String id, String device, String name, String platform) throws IOException {
            if (!validId(id) || !device.matches("[0-9a-f]{64}")
                    || !("windows".equals(platform) || "macos".equals(platform) || "linux".equals(platform)))
                throw new IOException("无线副屏邀请无效");
            this.id = id;
            this.device = device;
            this.name = name.replaceAll("[\\p{C}\\p{Zl}\\p{Zp}]", "").trim();
            this.platform = platform;
        }

        static Invitation from(JSONObject data) {
            if (data == null) return null;
            try {
                return new Invitation(data.getString("id"), data.getString("device"),
                        data.getString("name"), data.getString("platform"));
            } catch (Exception invalid) { return null; }
        }

        static boolean validId(String id) { return id.matches("[a-zA-Z0-9_-]{1,128}"); }

        boolean matches(String controller, String target, String mode, String local) {
            return "control".equals(mode) && local != null && local.length() == 64 && !local.equals(device)
                    && controller.equals("m" + local.substring(0, 23))
                    && target.equals("m" + device.substring(0, 23));
        }

        boolean same(Invitation next) {
            return next != null && next.id.equals(id) && next.device.equals(device)
                    && next.platform.equals(platform) && next.name.equals(name);
        }
    }

    final Invitation invite;
    private final Set<String> previousNames = new HashSet<>();
    private final Set<Integer> previousKeys = new HashSet<>();
    private String created;
    private int key, selected = -1;
    private PeerInfo screens;
    private DisplayInfo pinned;
    private volatile boolean switched;
    private volatile boolean connected;
    private boolean acceptRequested;

    WirelessDisplay(Invitation invite) { this.invite = invite; }

    static Map<String, Integer> owned(JSONObject json) throws IOException {
        Map<String, Integer> owned = new HashMap<>();
        if (json == null) throw new IOException("主机无法确认扩展屏归属");
        java.util.Iterator<String> names = json.keys();
        while (names.hasNext()) {
            String name = names.next();
            int key = json.optInt(name, 0);
            if (name.isEmpty() || key <= 0 || owned.containsValue(key)) throw new IOException("扩展屏标识无效");
            owned.put(name, key);
        }
        return owned;
    }

    void begin(PeerInfo login, boolean secured, boolean supported, Map<String, Integer> owned) throws IOException {
        String platform = "Mac OS".equalsIgnoreCase(login.getPlatform()) ? "macos" : login.getPlatform();
        if (screens != null || !secured || !invite.platform.equalsIgnoreCase(platform))
            throw new IOException("无线副屏主机身份不匹配");
        if (!supported) throw new IOException("这台电脑不支持创建扩展屏");
        screens = login;
        for (DisplayInfo display : login.getDisplaysList()) previousNames.add(display.getName());
        previousNames.addAll(owned.keySet());
        previousKeys.addAll(owned.values());
    }

    int created(Map<String, Integer> now) throws IOException {
        if (screens == null) throw new IOException("主机尚未完成认证");
        String added = null;
        for (Map.Entry<String, Integer> entry : now.entrySet()) {
            if (previousNames.contains(entry.getKey()) || previousKeys.contains(entry.getValue())) continue;
            if (added != null) throw new IOException("无法区分新建的扩展屏");
            added = entry.getKey();
        }
        if (added == null || (created != null && (!created.equals(added) || key != now.get(added))))
            throw new IOException("无法确认新建的扩展屏");
        created = added;
        key = now.get(created);
        return locate();
    }

    int layout(PeerInfo topology) throws IOException {
        if (screens == null) throw new IOException("主机尚未完成认证");
        screens = topology;
        return locate();
    }

    // Creation and topology broadcasts may arrive in either order.
    private int locate() throws IOException {
        if (created == null) return -1;
        int index = -1;
        for (int i = 0; i < screens.getDisplaysCount(); i++) {
            if (!created.equals(screens.getDisplays(i).getName())) continue;
            if (index >= 0) throw new IOException("扩展屏标识不唯一");
            index = i;
        }
        if (selected >= 0) {
            if (index != selected || !sameSize(screens.getDisplays(index)))
                throw new IOException("副屏布局已变化，请从电脑重新连接");
            pinned = screens.getDisplays(index);
            return -1;
        }
        if (index < 0) return -1;
        pinned = screens.getDisplays(index);
        if (pinned.getWidth() < 1 || pinned.getHeight() < 1 || pinned.getWidth() > 16384
                || pinned.getHeight() > 16384) throw new IOException("不支持该扩展屏尺寸");
        selected = index;
        return index;
    }

    private boolean sameSize(DisplayInfo display) {
        return pinned.getWidth() == display.getWidth() && pinned.getHeight() == display.getHeight();
    }

    DisplayInfo panel() { return pinned; }

    boolean confirm(SwitchDisplay display) throws IOException {
        if (selected < 0 || display.getDisplay() != selected) {
            if (switched) throw new IOException("副屏已断开");
            return false; // The host can announce the original monitor during display creation.
        }
        if (pinned.getWidth() != display.getWidth() || pinned.getHeight() != display.getHeight())
            throw new IOException("扩展屏尺寸不匹配");
        // The desktop can move the same monitor while the receiver stays connected.
        pinned = pinned.toBuilder().setX(display.getX()).setY(display.getY()).build();
        if (switched) return false;
        switched = true;
        return true;
    }

    boolean acceptsFrame(int display) { return switched && display == selected; }
    boolean connected() { return connected; }

    JSONObject accept(Account account) throws Exception {
        acceptRequested = true;
        JSONObject grant = new JSONObject(account.wirelessDisplay("accept", invite.id));
        if (!grant.optBoolean("wirelessDisplay") || !Invitation.validId(grant.optString("id"))
                || !invite.matches(grant.optString("controller"), grant.optString("target"),
                        grant.optString("mode"), account.device) || grant.optString("secret").isEmpty())
            throw new IOException("无线副屏授权与邀请不匹配");
        return grant;
    }

    synchronized void firstFrame(Account account) throws Exception {
        if (!switched || connected) return;
        account.wirelessDisplay("connected", invite.id);
        connected = true;
    }

    synchronized void failed(Account account) {
        if (connected) return;
        try { account.wirelessDisplay(acceptRequested ? "failed" : "decline", invite.id); }
        catch (Exception ignored) {}
    }

    static boolean pointerOnly(Message input) {
        if (input.hasPointerDeviceEvent()) return input.getPointerDeviceEvent().hasMeetdeskTouch()
                && input.getPointerDeviceEvent().getModifiersCount() == 0;
        if (!input.hasMouseEvent() || input.getMouseEvent().getModifiersCount() != 0) return false;
        int mask = input.getMouseEvent().getMask();
        return mask == 0 || mask == 9 || mask == 10;
    }
}
