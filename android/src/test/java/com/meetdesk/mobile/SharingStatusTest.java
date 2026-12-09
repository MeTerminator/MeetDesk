package com.meetdesk.mobile;

import static org.junit.Assert.assertEquals;

import org.junit.Test;

public class SharingStatusTest {
    @Test
    public void toolSessionsCanStartBeforeViewingAndOutliveIt() {
        HostTransport.SharingStatus state = new HostTransport.SharingStatus();
        state.connected(false, false);
        state.connected(true, false);
        state.connected(false, false);
        state.disconnected(false);
        assertEquals("同账号设备正在观看，并有远程工具连接", state.label());
        state.disconnected(true);
        assertEquals("同账号设备正在使用远程工具", state.label());
        state.disconnected(false);
        assertEquals("已共享屏幕", state.label());
    }

    @Test
    public void revocationIsVisibleBeforeTheNextViewerUpdate() {
        HostTransport.SharingStatus state = new HostTransport.SharingStatus();
        state.connected(true, true);
        state.connected(false, false);
        assertEquals("同账号设备正在观看，并有远程工具连接 · 远程输入已关闭",
                HostTransport.SharingStatus.withoutInput(state.label()));
        state.connected(true, false);
        assertEquals("同账号设备正在观看，并有远程工具连接 · 远程输入已关闭",
                HostTransport.SharingStatus.withoutInput(state.label()));
        state.disconnected(true);
        assertEquals("同账号设备正在使用远程工具 · 远程输入已关闭",
                HostTransport.SharingStatus.withoutInput(state.label()));
    }

    @Test
    public void closingToolWhileControllingRestoresControlStatus() {
        HostTransport.SharingStatus state = new HostTransport.SharingStatus();
        state.connected(true, true);
        state.connected(false, false);
        assertEquals("同账号设备正在控制，并有远程工具连接", state.label());
        state.disconnected(false);
        assertEquals("同账号设备正在控制", state.label());
        state.disconnected(true);
        assertEquals("已共享屏幕", state.label());
    }
}
