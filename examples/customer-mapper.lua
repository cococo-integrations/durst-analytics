-- Example Script for the optional `customer_mapper` binding.
--
-- Each hook receives the default as its last argument. Leave a hook out, or
-- return nil, to keep the shared default. As written, this file changes
-- nothing. `job`, `event` and `printer` are Durst API records as received.

local M = {}

-- Whether the job is reported. Default: it has an end time.
function M.include_job(job, printer, default)
  return nil
end

-- The Cococo job number. Default: the Durst job's externalId.
function M.job_number(job, printer, default)
  return nil
end

-- PRODUCTION, SETUP, PROOF, CALIBRATION or TEST. Default from the Durst
-- category: Order, Test, Profiling, Proofing, Setup; anything else PRODUCTION.
function M.run_kind(job, printer, default)
  return nil
end

-- An operation ID, or false for none. Default: the job's only operation on
-- the printer's work centre.
function M.select_operation(job, operations, default)
  return nil
end

-- The report's capability code. Default: PRINT_WIDE_FORMAT.
function M.capability_code(job, printer, default)
  return nil
end

-- Name of a work centre created for a printer. Default: systemName, else
-- systemNumber.
function M.work_center_name(printer, default)
  return nil
end

-- Replace the whole production report input.
function M.map_report(job, printer, default)
  return nil
end

-- Replace the status event input, or return false to leave the event out.
function M.map_status(event, printer, default)
  return nil
end

return M
