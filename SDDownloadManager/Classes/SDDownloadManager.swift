//
//  SDDownloadManager.swift
//  SDDownloadManager
//
//  Created by Sagar Dagdu on 8/4/17.
//  Copyright © 2017 Sagar Dagdu. All rights reserved.
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in
//  all copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
//  THE SOFTWARE.

//
//  SDDownloadManager.swift
//  Forked Swift6-safe implementation
//
//  Created by ChatGPT on 2025-11-15
//

import Foundation
import UIKit
import UserNotifications

// Keep the existing SDDownloadObject model available in the repo.
// Make sure SDFileUtils.moveFile(...) exists and behaves as before.

public final class SDDownloadManager: NSObject {
    public typealias DownloadCompletionBlock = (_ error: Error?, _ fileUrl: URL?) -> Void
    public typealias DownloadProgressBlock = (_ progress: CGFloat) -> Void
    public typealias BackgroundDownloadCompletionHandler = () -> Void

    // MARK: - Private state moved into actor for concurrency safety
    private actor DownloadStore {
        private var store: [String: SDDownloadObject] = [:]

        func getAllKeys() -> [String] {
            Array(store.keys)
        }

        func getDownload(forKey key: String) -> SDDownloadObject? {
            store[key]
        }

        func setDownload(_ download: SDDownloadObject, forKey key: String) {
            store[key] = download
        }

        func removeDownload(forKey key: String) {
            store.removeValue(forKey: key)
        }

        func removeAll() {
            store.removeAll()
        }
    }

    private let downloadStore = DownloadStore()

    // MARK: - URLSession properties (kept in the class)
    // We keep these as vars; the mutable state they manage is controlled via delegate callbacks
    private var session: URLSession!
    private var backgroundSession: URLSession!

    // Configuration flags and callbacks
    public var backgroundCompletionHandler: BackgroundDownloadCompletionHandler?
    public var showLocalNotificationOnBackgroundDownloadDone = true
    public var localNotificationText: String?

    public static let shared = SDDownloadManager()

    // MARK: - Init
    public override init() {
        super.init()

        // Default session with delegate = self
        let sessionConfiguration = URLSessionConfiguration.default
        // keep behavior similar to original
        sessionConfiguration.waitsForConnectivity = true
        session = URLSession(configuration: sessionConfiguration, delegate: self, delegateQueue: nil)

        // background session
        if let bundleId = Bundle.main.bundleIdentifier {
            let backgroundConfiguration = URLSessionConfiguration.background(withIdentifier: bundleId + ".sddownloadmanager.background")
            backgroundSession = URLSession(configuration: backgroundConfiguration, delegate: self, delegateQueue: OperationQueue())
        } else {
            // fallback to default if no bundle id (shouldn't happen in normal app)
            backgroundSession = URLSession(configuration: .background(withIdentifier: UUID().uuidString), delegate: self, delegateQueue: OperationQueue())
        }
    }

    // MARK: - Public methods (APIs kept similar to original)

    /// Kick off a download. Returns a key (url.absoluteString) or nil on failure.
    @discardableResult
    public func downloadFile(withRequest request: URLRequest,
                             inDirectory directory: String? = nil,
                             withName fileName: String? = nil,
                             shouldDownloadInBackground: Bool = false,
                             onProgress progressBlock: DownloadProgressBlock? = nil,
                             onCompletion completionBlock: @escaping DownloadCompletionBlock) -> String?
    {
        guard let url = request.url else {
            completionBlock(NSError(domain: "SDDownloadManager", code: 0, userInfo: [NSLocalizedDescriptionKey: "Invalid URL"]), nil)
            return nil
        }

        let key = getDownloadKey(withUrl: url)

        // Check if already in-progress
        Task {
            if await isDownloadInProgress(forKey: key) {
                DispatchQueue.main.async {
                    completionBlock(NSError(domain: "SDDownloadManager", code: 1, userInfo: [NSLocalizedDescriptionKey: "Download already in progress"]), nil)
                }
                return
            }

            // create task
            let downloadTask: URLSessionDownloadTask
            if shouldDownloadInBackground {
                downloadTask = self.backgroundSession.downloadTask(with: request)
            } else {
                downloadTask = self.session.downloadTask(with: request)
            }

            let download = SDDownloadObject(downloadTask: downloadTask,
                                            progressBlock: progressBlock,
                                            completionBlock: completionBlock,
                                            fileName: fileName,
                                            directoryName: directory)

            // store in actor
            await downloadStore.setDownload(download, forKey: key)

            downloadTask.resume()
        }

        return key
    }

    public func getDownloadKey(withUrl url: URL) -> String {
        return url.absoluteString
    }

    public func currentDownloads() async -> [String] {
        await downloadStore.getAllKeys()
    }

    public func cancelAllDownloads() {
        Task {
            let keys = await downloadStore.getAllKeys()
            for key in keys {
                if let download = await downloadStore.getDownload(forKey: key) {
                    download.downloadTask.cancel()
                }
            }
            await downloadStore.removeAll()
        }
    }

    public func cancelDownload(forUniqueKey key: String?) {
        guard let key = key else { return }
        Task {
            if let download = await downloadStore.getDownload(forKey: key) {
                download.downloadTask.cancel()
            }
            await downloadStore.removeDownload(forKey: key)
        }
    }

    public func pause(forUniqueKey key: String?) {
        guard let key = key else { return }
        Task {
            if let download = await downloadStore.getDownload(forKey: key) {
                download.downloadTask.suspend()
            }
        }
    }

    public func resume(forUniqueKey key: String?) {
        guard let key = key else { return }
        Task {
            if let download = await downloadStore.getDownload(forKey: key) {
                download.downloadTask.resume()
            }
        }
    }

    public func isDownloadInProgress(forKey key: String?) async -> Bool {
        guard let key = key else { return false }
        return (await downloadStore.getDownload(forKey: key)) != nil
    }

    public func alterDownload(withKey key: String?,
                              onProgress progressBlock: DownloadProgressBlock?,
                              onCompletion completionBlock: @escaping DownloadCompletionBlock)
    {
        guard let key = key else { return }
        Task {
            if let existing = await downloadStore.getDownload(forKey: key) {
                existing.progressBlock = progressBlock
                existing.completionBlock = completionBlock
                await downloadStore.setDownload(existing, forKey: key)
            }
        }
    }

    // MARK: - Private helpers

    private func showLocalNotification(withText text: String) {
        let notificationCenter = UNUserNotificationCenter.current()
        notificationCenter.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized else {
                // not authorized
                return
            }

            let content = UNMutableNotificationContent()
            content.title = text
            content.sound = UNNotificationSound.default
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 0.1, repeats: false)
            let identifier = "SDDownloadManagerNotification"
            let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
            notificationCenter.add(request) { error in
                if let error = error {
                    print("Could not schedule notification, error: \(error)")
                }
            }
        }
    }
}

// MARK: - URLSession delegate callbacks
extension SDDownloadManager: URLSessionDelegate, URLSessionDownloadDelegate {
    // download finished to temp location
    public func urlSession(_ session: URLSession,
                           downloadTask: URLSessionDownloadTask,
                           didFinishDownloadingTo location: URL)
    {
        // determine key (url string)
        guard let urlString = downloadTask.originalRequest?.url?.absoluteString else { return }

        Task {
            guard let download = await downloadStore.getDownload(forKey: urlString) else {
                // no mapping found; nothing to do
                return
            }

            // evaluate HTTP status if available
            if let response = downloadTask.response as? HTTPURLResponse {
                let statusCode = response.statusCode
                if statusCode >= 400 {
                    let error = NSError(domain: "HttpError", code: statusCode, userInfo: [NSLocalizedDescriptionKey: HTTPURLResponse.localizedString(forStatusCode: statusCode)])
                    DispatchQueue.main.async {
                        download.completionBlock(error, nil)
                    }
                    await downloadStore.removeDownload(forKey: urlString)
                    return
                }

                // assemble file name and move file
                let fileName = download.fileName ?? response.suggestedFilename ?? downloadTask.originalRequest?.url?.lastPathComponent ?? "unknown"
                let directoryName = download.directoryName

                let fileMovingResult = SDFileUtils.moveFile(fromUrl: location, toDirectory: directoryName, withName: fileName)
                let didSucceed = fileMovingResult.0
                let error = fileMovingResult.1
                let finalFileUrl = fileMovingResult.2

                DispatchQueue.main.async {
                    didSucceed ? download.completionBlock(nil, finalFileUrl) : download.completionBlock(error, nil)
                }
            } else {
                // No HTTP response — still try to move and complete
                let fileName = download.fileName ?? downloadTask.originalRequest?.url?.lastPathComponent ?? "unknown"
                let fileMovingResult = SDFileUtils.moveFile(fromUrl: location, toDirectory: download.directoryName, withName: fileName)
                let didSucceed = fileMovingResult.0
                let error = fileMovingResult.1
                let finalFileUrl = fileMovingResult.2

                DispatchQueue.main.async {
                    didSucceed ? download.completionBlock(nil, finalFileUrl) : download.completionBlock(error, nil)
                }
            }

            // remove from store
            await downloadStore.removeDownload(forKey: urlString)
        }
    }

    // progress updates
    public func urlSession(_ session: URLSession,
                           downloadTask: URLSessionDownloadTask,
                           didWriteData bytesWritten: Int64,
                           totalBytesWritten: Int64,
                           totalBytesExpectedToWrite: Int64)
    {
        guard totalBytesExpectedToWrite > 0 else { return }
        guard let urlString = downloadTask.originalRequest?.url?.absoluteString else { return }

        Task {
            guard let download = await downloadStore.getDownload(forKey: urlString) else { return }
            guard let progressBlock = download.progressBlock else { return }

            let progress = CGFloat(totalBytesWritten) / CGFloat(totalBytesExpectedToWrite)
            DispatchQueue.main.async {
                progressBlock(progress)
            }
        }
    }

    // task completed with error
    public func urlSession(_ session: URLSession,
                           task: URLSessionTask,
                           didCompleteWithError error: Error?)
    {
        // if we got an error, map it to the original download
        guard let downloadTask = task as? URLSessionDownloadTask,
              let urlString = downloadTask.originalRequest?.url?.absoluteString
        else {
            return
        }

        guard let err = error else {
            // If no error, didFinishDownloadingTo should have been called (or we handle it elsewhere)
            return
        }

        Task {
            if let download = await downloadStore.getDownload(forKey: urlString) {
                DispatchQueue.main.async {
                    download.completionBlock(err, nil)
                }
                await downloadStore.removeDownload(forKey: urlString)
            }
        }
    }

    // background events finished
    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        // preserve behavior: when background tasks finished, call completion handler and optionally show notification
        session.getTasksWithCompletionHandler { _, _, downloadTasks in
            if downloadTasks.isEmpty {
                DispatchQueue.main.async {
                    self.backgroundCompletionHandler?()

                    if self.showLocalNotificationOnBackgroundDownloadDone {
                        let notificationText = self.localNotificationText ?? "Download completed"
                        self.showLocalNotification(withText: notificationText)
                    }

                    self.backgroundCompletionHandler = nil
                }
            }
        }
    }
}
