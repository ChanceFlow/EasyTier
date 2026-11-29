package com.kkrainbow.easytier_flutter;

oneway interface IEasyTierVpnCallback {
    void onCoreEvent(String eventJson);
    void onStateChanged(String snapshotJson);
}
