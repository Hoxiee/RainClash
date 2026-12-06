package com.rainclash.core;

import android.os.ParcelFileDescriptor;

interface ITunCallbacks {
    boolean protect(in ParcelFileDescriptor fd);

    int resolveUid(
        int protocol,
        String sourceHost,
        int sourcePort,
        String targetHost,
        int targetPort
    );

    String resolvePackage(int uid);
}
