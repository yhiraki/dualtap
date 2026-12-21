// Staging.swift — naming of the per-recording staging directory.
import Foundation

// stagingDirName returns the staging directory name to try for a recording that
// started at `timestamp` (second resolution). attempt 0 is the plain timestamp;
// later attempts add "_2", "_3", ... so two recordings started in the same second
// never share (and never delete) each other's directory.
public func stagingDirName(timestamp: String, attempt: Int) -> String {
    attempt <= 0 ? timestamp : "\(timestamp)_\(attempt + 1)"
}
