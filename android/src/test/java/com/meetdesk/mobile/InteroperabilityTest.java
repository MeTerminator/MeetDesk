package com.meetdesk.mobile;

import static org.junit.Assert.*;

import com.google.protobuf.ByteString;
import com.iwebpp.crypto.TweetNaclFast;

import hbb.MessageOuterClass.*;

import org.junit.Test;

import java.io.IOException;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.concurrent.*;

public class InteroperabilityTest {
    @Test
    public void encryptedFramesRoundTrip() throws Exception {
        TweetNaclFast.Signature.KeyPair signing = TweetNaclFast.Signature.keyPair();
        try (ServerSocket listener = new ServerSocket(0, 1, InetAddress.getLoopbackAddress());
                Wire client =
                        new Wire(new Socket(listener.getInetAddress(), listener.getLocalPort()));
                Wire server = new Wire(listener.accept())) {
            FutureTask<Void> host =
                    new FutureTask<>(
                            () -> {
                                server.acceptHandshake("peer", signing);
                                server.send(Message.parseFrom(server.read()));
                                return null;
                            });
            new Thread(host).start();
            client.handshake("peer", signing.getPublicKey());
            Message packet =
                    Message.newBuilder()
                            .setAudioFrame(
                                    AudioFrame.newBuilder()
                                            .setData(ByteString.copyFrom(new byte[70000])))
                            .build();
            client.send(packet);
            assertEquals(packet, Message.parseFrom(client.read()));
            host.get(5, TimeUnit.SECONDS);
        }
    }

    @Test
    public void shareRejectsPathsOutsideRoot() throws Exception {
        Path parent = Files.createTempDirectory("meetdesk-test");
        Path root = Files.createDirectory(parent.resolve("shared"));
        try (ServerSocket listener = new ServerSocket(0, 1, InetAddress.getLoopbackAddress());
                Wire client =
                        new Wire(new Socket(listener.getInetAddress(), listener.getLocalPort()));
                Wire server = new Wire(listener.accept());
                HostedFiles host = new HostedFiles(root.toFile(), server)) {
            FileAction create =
                    FileAction.newBuilder()
                            .setCreate(FileDirCreate.newBuilder().setId(42).setPath("../outside"))
                            .build();
            host.handle(Message.newBuilder().setFileAction(create).build());
            FileResponse reply = Message.parseFrom(client.read()).getFileResponse();
            assertTrue(reply.hasError());
            assertEquals(42, reply.getError().getId());
            assertFalse(Files.exists(parent.resolve("outside")));
        } finally {
            Files.delete(root);
            Files.delete(parent);
        }
    }

    @Test
    public void receiveFileWithoutDigestCommitsOnlyCompleteNewFile() throws Exception {
        Path shared = Files.createTempDirectory("meetdesk-transfer");
        Path destination = shared.resolve("received.txt");
        ByteString data = ByteString.copyFromUtf8("MeetDesk");
        int id = 7;
        try (ServerSocket listener = new ServerSocket(0, 1, InetAddress.getLoopbackAddress());
                Wire client =
                        new Wire(new Socket(listener.getInetAddress(), listener.getLocalPort()));
                Wire server = new Wire(listener.accept());
                HostedFiles host = new HostedFiles(shared.toFile(), server)) {
            Message receive =
                    Message.newBuilder()
                            .setFileAction(
                                    FileAction.newBuilder()
                                            .setReceive(
                                                    FileTransferReceiveRequest.newBuilder()
                                                            .setId(id)
                                                            .setPath("/received.txt")
                                                            .addFiles(
                                                                    FileEntry.newBuilder()
                                                                            .setEntryType(
                                                                                    FileType.File)
                                                                            .setSize(data.size()))))
                            .build();
            FileTransferBlock.Builder block = FileTransferBlock.newBuilder().setId(id);
            Message payload =
                    Message.newBuilder()
                            .setFileResponse(
                                    FileResponse.newBuilder().setBlock(block.setData(data)))
                            .build();
            host.handle(receive);
            host.handle(payload);
            assertFalse(Files.exists(destination));
            host.handle(
                    Message.newBuilder()
                            .setFileResponse(FileResponse.newBuilder().setBlock(block.clearData()))
                            .build());
            assertArrayEquals(data.toByteArray(), Files.readAllBytes(destination));
            host.handle(
                    Message.newBuilder()
                            .setFileResponse(
                                    FileResponse.newBuilder()
                                            .setDone(
                                                    FileTransferDone.newBuilder()
                                                            .setId(id)
                                                            .setFileNum(1)))
                            .build());
            assertTrue(Message.parseFrom(client.read()).getFileResponse().hasDone());
            host.handle(receive);
            host.handle(payload);
            assertTrue(Message.parseFrom(client.read()).getFileResponse().hasError());
            assertArrayEquals(data.toByteArray(), Files.readAllBytes(destination));
        } finally {
            Files.deleteIfExists(destination);
            Files.delete(shared);
        }
    }

    @Test
    public void mappingRequiresLoginDestination() throws Exception {
        PortForward authorized =
                PortForward.newBuilder().setHost("localhost").setPort(9123).build();
        try (Channels channels = new Channels(null, authorized, s -> {})) {
            PortForwardChannel wrongTarget =
                    PortForwardChannel.newBuilder()
                            .setOpen(
                                    PortForwardOpen.newBuilder()
                                            .setChannelId(1)
                                            .setHost("localhost")
                                            .setPort(9124))
                            .build();
            assertThrows(IOException.class, () -> channels.handle(wrongTarget));
        }
    }
}
