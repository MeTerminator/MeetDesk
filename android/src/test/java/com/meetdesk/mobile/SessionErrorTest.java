package com.meetdesk.mobile;

import org.junit.Test;
import static org.junit.Assert.*;

public class SessionErrorTest {
    @Test public void distinguishesDeviceLookupFromRenewal() {
        assertTrue(new Account.ServiceError("POST", "sessions", 404).getMessage().contains("设备列表"));
        assertTrue(new Account.ServiceError("GET", "sessions/id", 404).getMessage().contains("会话授权"));
        assertEquals("账号服务返回 404", new Account.ServiceError("GET", "sessions/id/direct", 404).getMessage());
    }

    @Test public void conflictsAndExpiredLoginHaveDifferentRecoveryActions() {
        assertTrue(new Account.ServiceError("POST", "sessions", 409).getMessage().contains("主机已开启共享"));
        assertTrue(new Account.ServiceError("POST", "pulse", 401).getMessage().contains("重新登录"));
        assertEquals("账号服务返回 503", new Account.ServiceError("GET", "sessions/id", 503).getMessage());
    }
}
