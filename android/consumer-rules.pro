# AdTo: what InstallReferrers.kt looks up by name in the Samsung Galaxy Store
# and Xiaomi GetApps referrer libraries. An app adds those libraries itself and
# neither ships rules of its own, so without these R8 removes them and the
# referrer reads "not_available". One file for every AdTo SDK; flutter_adto
# holds the original. tool/check_r8_keeps.sh checks it on a release APK.
#
# An app without a library: its rules match nothing.
-dontwarn com.samsung.android.sdk.sinstallreferrer.api.InstallReferrerClient, com.samsung.android.sdk.sinstallreferrer.api.InstallReferrerClient$Builder, com.samsung.android.sdk.sinstallreferrer.api.InstallReferrerStateListener, com.samsung.android.sdk.sinstallreferrer.api.ReferrerDetails
-dontwarn com.miui.referrer.api.GetAppsReferrerClient, com.miui.referrer.api.GetAppsReferrerClient$Companion, com.miui.referrer.api.GetAppsReferrerClient$Builder, com.miui.referrer.api.GetAppsReferrerStateListener, com.miui.referrer.api.GetAppsReferrerDetails

# Samsung: samsung_galaxystore_install_referrer
-keep class com.samsung.android.sdk.sinstallreferrer.api.InstallReferrerClient {
    public static *** newBuilder(android.content.Context);
    public void startConnection(com.samsung.android.sdk.sinstallreferrer.api.InstallReferrerStateListener);
    public *** getInstallReferrer();
    public void endConnection();
}
-keep class com.samsung.android.sdk.sinstallreferrer.api.InstallReferrerClient$Builder {
    public *** build();
}
-keep interface com.samsung.android.sdk.sinstallreferrer.api.InstallReferrerStateListener {
    void onInstallReferrerSetupFinished(int);
    void onInstallReferrerServiceDisconnected();
}
-keep class com.samsung.android.sdk.sinstallreferrer.api.ReferrerDetails {
    public java.lang.String getInstallReferrer();
    public long getReferrerClickTimestampSeconds();
    public long getInstallBeginTimestampSeconds();
}

# Xiaomi: com.miui.referrer:homereferrer
-keep class com.miui.referrer.api.GetAppsReferrerClient {
    public static *** Companion;
    public void startConnection(com.miui.referrer.api.GetAppsReferrerStateListener);
    public *** getInstallReferrer();
    public void endConnection();
}
-keep class com.miui.referrer.api.GetAppsReferrerClient$Companion {
    public *** newBuilder(android.content.Context);
}
-keep class com.miui.referrer.api.GetAppsReferrerClient$Builder {
    public *** build();
}
-keep interface com.miui.referrer.api.GetAppsReferrerStateListener {
    void onGetAppsReferrerSetupFinished(int);
    void onGetAppsServiceDisconnected();
}
-keep class com.miui.referrer.api.GetAppsReferrerDetails {
    public java.lang.String getInstallReferrer();
    public java.lang.String getInstallVersion();
    public long getReferrerClickTimestampSeconds();
    public long getInstallBeginTimestampSeconds();
    public long getReferrerClickTimestampServerSeconds();
    public long getInstallBeginTimestampServerSeconds();
}
