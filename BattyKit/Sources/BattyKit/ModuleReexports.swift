// ModuleReexports.swift

@_exported import BattyHostTerminals
@_exported import BattyPaneModel
@_exported import BattySystemSupport
import BattyServe

/// BattyKit keeps its own name for the signal type that BattySystemSupport uses.
typealias ProcessSignal = BattyServe.ProcessSignal
