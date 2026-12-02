package com.meetdesk.mobile;

import java.io.IOException;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetAddress;
import java.net.InterfaceAddress;
import java.net.NetworkInterface;
import java.util.Collections;
import java.util.LinkedHashSet;
import java.util.Set;

final class WakeOnLan {
    static byte[] macAddress(String mac) {
        String hex = mac.trim().replace(":", "").replace("-", "");
        if (!hex.matches("[0-9a-fA-F]{12}")
                || hex.equals("000000000000")
                || (Integer.parseInt(hex.substring(0, 2), 16) & 1) != 0)
            throw new IllegalArgumentException("请输入有效的网卡 MAC 地址");
        byte[] address = new byte[6];
        for (int i = 0; i < address.length; i++)
            address[i] = (byte) Integer.parseInt(hex.substring(i * 2, i * 2 + 2), 16);
        return address;
    }

    static byte[] packet(String mac) {
        return packet(macAddress(mac));
    }

    static byte[] packet(byte[] address) {
        if (address.length != 6 || (address[0] & 1) != 0 || java.util.Arrays.equals(address, new byte[6]))
            throw new IllegalArgumentException("无效的网卡 MAC 地址");
        byte[] bytes = new byte[102];
        java.util.Arrays.fill(bytes, 0, 6, (byte) 0xff);
        for (int offset = 6; offset < bytes.length; offset += 6)
            System.arraycopy(address, 0, bytes, offset, 6);
        return bytes;
    }

    static void wake(byte[] packet) throws IOException {
        Set<InetAddress> destinations = new LinkedHashSet<>();
        for (NetworkInterface network : Collections.list(NetworkInterface.getNetworkInterfaces())) {
            if (network.isUp() && !network.isLoopback()) {
                for (InterfaceAddress address : network.getInterfaceAddresses()) {
                    if (address.getBroadcast() != null) destinations.add(address.getBroadcast());
                }
            }
        }
        if (destinations.isEmpty()) destinations.add(InetAddress.getByName("255.255.255.255"));
        try (DatagramSocket socket = new DatagramSocket()) {
            socket.setBroadcast(true);
            IOException last = null;
            boolean delivered = false;
            for (InetAddress target : destinations) {
                try {
                    socket.send(new DatagramPacket(packet, packet.length, target, 9));
                    delivered = true;
                } catch (IOException error) {
                    last = error;
                }
            }
            if (!delivered && last != null) throw last;
        }
    }
}
