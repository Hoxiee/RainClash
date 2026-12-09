package com.rainclash.core;

import android.os.ParcelFileDescriptor;
import com.rainclash.core.ICoreBytesCallback;
import com.rainclash.core.ICoreEventListener;
import com.rainclash.core.ICoreTextCallback;
import com.rainclash.core.ITunCallbacks;

interface ICoreService {
    void invokeMethod(String data, ICoreBytesCallback callback);

    void invokeMethodFile(String path, ICoreBytesCallback callback);

    void quickSetup(String initParams, String setupParams, ICoreTextCallback callback);

    void quickSetupFile(
        String initPath,
        String setupPath,
        ICoreTextCallback callback
    );

    void setEventListener(ICoreEventListener listener);

    void clearEventListener();

    void stopForegroundNotification();

    boolean startTun(
        in ParcelFileDescriptor fd,
        ITunCallbacks callbacks,
        String stack,
        String address,
        String dns,
        String options
    );

    void stopTun();

    boolean setOnDemandPaused(boolean paused, boolean fullStop);

    void startListener();

    void stopListener();


    void updateDns(String dns);

    void resetNetwork();

    void setRcxHints(String json);

    void setRcxHintsFile(String path);

    String getTraffic(boolean onlyStatisticsProxy);

    String getTotalTraffic(boolean onlyStatisticsProxy);

    String getNotificationServer(String group);

}
