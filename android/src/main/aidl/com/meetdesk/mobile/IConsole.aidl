package com.meetdesk.mobile;
import android.os.ParcelFileDescriptor;
interface IConsole {
    ParcelFileDescriptor open(int rows, int cols);
    void resize(int rows, int cols);
    void interruptCommand();
    void stop();
}
