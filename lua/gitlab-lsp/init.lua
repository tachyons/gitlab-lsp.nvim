-- GitLab LSP with OAuth Device Flow

local M = {}
local curl = require('plenary.curl')
local json = vim.json

-- Configuration
M.config = {
  gitlab_url = "https://gitlab.com",
  client_id = "5f1f9933c9bff0a3e908007703f260bf1ff87bcdb91d38279a9f0d0ddecceadf",
  scopes = "api",  -- GitLab device flow - start with minimal scope
  token_file = vim.fn.stdpath('data') .. '/gitlab_oauth_token.json',
  filetypes = { "ruby", "go", "javascript", "typescript", "rust", "lua", "python" },
  stream_code_generations = false,
  enable_secret_redaction = true,
  log_level = "info",
}

-- OAuth Device Flow Implementation
local function save_token(token_data)
  -- Add timestamp when token was saved
  token_data.saved_at = os.time()
  
  local file = io.open(M.config.token_file, 'w')
  if file then
    file:write(json.encode(token_data))
    file:close()
    return true
  end
  return false
end

local function load_token()
  local file = io.open(M.config.token_file, 'r')
  if file then
    local content = file:read('*all')
    file:close()
    local ok, token_data = pcall(json.decode, content)
    if ok then return token_data end
  end
  return nil
end

local function is_token_expired(token_data)
  if not token_data or not token_data.saved_at or not token_data.expires_in then
    return true
  end
  
  local current_time = os.time()
  local token_age = current_time - token_data.saved_at
  -- Add 60 second buffer before actual expiry
  return token_age >= (token_data.expires_in - 60)
end

local function refresh_access_token(refresh_token)
  vim.notify('Refreshing GitLab OAuth token...', vim.log.levels.INFO)
  
  local response = curl.post(M.config.gitlab_url .. '/oauth/token', {
    body = string.format(
      'client_id=%s&refresh_token=%s&grant_type=refresh_token',
      M.config.client_id,
      refresh_token
    ),
    headers = {
      ['Content-Type'] = 'application/x-www-form-urlencoded',
    },
  })

  -- Debug output
  -- vim.notify(string.format(
  --   'Token Refresh Response:\nStatus: %s\nBody: %s',
  --   response.status,
  --   response.body
  -- ), vim.log.levels.DEBUG)

  if response.status ~= 200 then
    vim.notify(
      string.format('Failed to refresh token. Status: %s\nResponse: %s', 
        response.status, 
        response.body
      ),
      vim.log.levels.ERROR
    )
    return nil
  end

  local ok, body = pcall(json.decode, response.body)
  if not ok then
    vim.notify('Failed to parse refresh response: ' .. response.body, vim.log.levels.ERROR)
    return nil
  end
  
  if body.access_token then
    vim.notify('Token refreshed successfully', vim.log.levels.INFO)
    save_token(body)
    return body
  else
    vim.notify(
      string.format('Token refresh failed: %s', body.error or 'unknown error'),
      vim.log.levels.ERROR
    )
    return nil
  end
end

local function get_valid_token()
  local token_data = load_token()
  
  if not token_data then
    return nil, 'no_token'
  end
  
  -- Check if token is expired
  if is_token_expired(token_data) then
    if token_data.refresh_token then
      -- Try to refresh the token
      local new_token_data = refresh_access_token(token_data.refresh_token)
      if new_token_data then
        return new_token_data.access_token, 'refreshed'
      else
        return nil, 'refresh_failed'
      end
    else
      return nil, 'expired_no_refresh'
    end
  end
  
  return token_data.access_token, 'valid'
end

local function device_authorization()
  vim.notify('Sending device authorization request...', vim.log.levels.DEBUG)
  
  local response = curl.post(M.config.gitlab_url .. '/oauth/authorize_device', {
    body = string.format(
      'client_id=%s&scope=%s',
      M.config.client_id,
      vim.fn.escape(M.config.scopes, ' ')
    ),
    headers = {
      ['Content-Type'] = 'application/x-www-form-urlencoded',
    },
  })

  -- Debug output
  -- vim.notify(string.format(
  --   'Device Authorization Response:\nStatus: %s\nBody: %s',
  --   response.status,
  --   response.body
  -- ), vim.log.levels.DEBUG)
  --
  -- if response.status ~= 200 then
  --   vim.notify(
  --     string.format(
  --       'Failed to start device authorization\nStatus Code: %s\nResponse: %s',
  --       response.status,
  --       response.body
  --     ),
  --     vim.log.levels.ERROR
  --   )
  --   return nil
  -- end

  local ok, decoded = pcall(json.decode, response.body)
  if not ok then
    vim.notify(
      string.format('Failed to parse response: %s\nRaw body: %s', decoded, response.body),
      vim.log.levels.ERROR
    )
    return nil
  end

  return decoded
end

local function poll_for_token(device_code, interval)
  local max_attempts = 60 -- 5 minutes with 5-second interval
  local attempts = 0

  local function poll()
    attempts = attempts + 1
    
    vim.notify(string.format('Polling for token (attempt %d/%d)...', attempts, max_attempts), vim.log.levels.DEBUG)
    
    local response = curl.post(M.config.gitlab_url .. '/oauth/token', {
      body = string.format(
        'client_id=%s&device_code=%s&grant_type=urn:ietf:params:oauth:grant-type:device_code',
        M.config.client_id,
        device_code
      ),
      headers = {
        ['Content-Type'] = 'application/x-www-form-urlencoded',
      },
    })

    -- Debug output
    -- vim.notify(string.format(
    --   'Token Poll Response:\nStatus: %s\nBody: %s',
    --   response.status,
    --   response.body
    -- ), vim.log.levels.DEBUG)

    local ok, body = pcall(json.decode, response.body)
    if not ok then
      vim.notify('Failed to parse token response: ' .. response.body, vim.log.levels.ERROR)
      return
    end

    if response.status == 200 and body.access_token then
      -- Success! Save the token
      save_token(body)
      vim.notify('GitLab OAuth authentication successful!', vim.log.levels.INFO)
      vim.schedule(function()
        M.start_lsp()
      end)
      return
    end
    
    -- Handle error responses (can be 400 or other status codes)
    if body.error == 'authorization_pending' then
      -- Still waiting for user authorization
      if attempts < max_attempts then
        vim.defer_fn(poll, interval * 1000)
      else
        vim.notify('Device authorization timed out', vim.log.levels.ERROR)
      end
    elseif body.error == 'slow_down' then
      -- Increase polling interval
      vim.defer_fn(poll, (interval + 5) * 1000)
    elseif body.error == 'access_denied' then
      vim.notify('Authorization was denied by the user', vim.log.levels.ERROR)
    elseif body.error == 'expired_token' then
      vim.notify('Device code has expired. Please run :GitLabAuth again', vim.log.levels.ERROR)
    else
      vim.notify(
        string.format('OAuth error: %s\nDescription: %s', 
          body.error or 'unknown',
          body.error_description or 'no description'
        ),
        vim.log.levels.ERROR
      )
    end
  end

  poll()
end

function M.authenticate()
  if not M.config.client_id then
    vim.notify(
      'GitLab OAuth client_id not configured. Set it with require("gitlab-lsp").setup({ client_id = "your_id" })',
      vim.log.levels.ERROR
    )
    return
  end

  vim.notify(
    string.format('Starting GitLab device authorization...\nUsing client_id: %s\nGitLab URL: %s',
      M.config.client_id,
      M.config.gitlab_url
    ),
    vim.log.levels.INFO
  )
  
  local auth_data = device_authorization()
  if not auth_data then return end

  -- Show the verification URI to the user
  local message = string.format(
    'GitLab Device Authorization\n\n' ..
    '1. Open: %s\n' ..
    '2. Enter code: %s\n\n' ..
    'Waiting for authorization...',
    auth_data.verification_uri,
    auth_data.user_code
  )

  vim.notify(message, vim.log.levels.INFO)

  -- Also copy the URL to clipboard if possible
  pcall(vim.fn.setreg, '+', auth_data.verification_uri)

  -- Start polling for token
  poll_for_token(auth_data.device_code, auth_data.interval or 5)
end

function M.start_lsp()
  local access_token, status = get_valid_token()
  
  if not access_token then
    local message = 'No valid GitLab OAuth token. '
    if status == 'no_token' then
      message = message .. 'Run :GitLabAuth to authenticate'
    elseif status == 'expired_no_refresh' then
      message = message .. 'Token expired without refresh token. Run :GitLabAuth to re-authenticate'
    elseif status == 'refresh_failed' then
      message = message .. 'Token refresh failed. Run :GitLabAuth to re-authenticate'
    end
    
    vim.notify(message, vim.log.levels.WARN)
    return
  end
  
  if status == 'refreshed' then
    vim.notify('Token was automatically refreshed', vim.log.levels.INFO)
  end

  -- Configure the LSP
  vim.lsp.config('gitlab_lsp', {
    cmd = {
      "npx",
      "--registry=https://gitlab.com/api/v4/packages/npm/",
      "@gitlab-org/gitlab-lsp",
      "--stdio",
    },
    filetypes = M.config.filetypes,
    root_markers = { ".git" },
    settings = {
      baseUrl = M.config.gitlab_url,
      token = access_token,
      logLevel = M.config.log_level,
      codeCompletion = {
        enableSecretRedaction = M.config.enable_secret_redaction,
      },
      featureFlags = {
        streamCodeGenerations = M.config.stream_code_generations,
      },
      telemetry = {
        enabled = true,
      },
    },
    -- Handle token validation errors from the server
    on_init = function(client)
      -- Listen for token validation errors
      client.handlers['$/gitlab/token/check'] = function(err, result)
        if result and result.reason then
          vim.notify(
            string.format('GitLab token error: %s - %s', 
              result.reason, 
              result.message or 'Please re-authenticate'
            ),
            vim.log.levels.ERROR
          )
          
          -- Try to refresh token if it's invalid
          local token_data = load_token()
          if token_data and token_data.refresh_token then
            vim.schedule(function()
              local new_token_data = refresh_access_token(token_data.refresh_token)
              if new_token_data then
                M.update_lsp_token(new_token_data.access_token)
              else
                vim.notify('Token refresh failed. Run :GitLabAuth to re-authenticate', vim.log.levels.WARN)
              end
            end)
          end
        end
      end
    end,
  })

  -- Enable the LSP
  vim.lsp.enable('gitlab_lsp')
  
  vim.notify('GitLab LSP started', vim.log.levels.INFO)
end

function M.update_lsp_token(new_token)
  -- Update the token in the running LSP client
  local clients = vim.lsp.get_clients({ name = 'gitlab_lsp' })
  for _, client in ipairs(clients) do
    -- Send configuration update with new token
    client.notify('workspace/didChangeConfiguration', {
      settings = {
        token = new_token,
      }
    })
  end
  vim.notify('LSP token updated', vim.log.levels.DEBUG)
end

function M.logout()
  -- Remove the token file
  local ok = os.remove(M.config.token_file)
  if ok then
    vim.notify('GitLab OAuth token removed. LSP restart required.', vim.log.levels.INFO)
    -- Stop the LSP client
    local clients = vim.lsp.get_clients({ name = 'gitlab_lsp' })
    for _, client in ipairs(clients) do
      client.stop()
    end
  else
    vim.notify('Failed to remove token file', vim.log.levels.ERROR)
  end
end

function M.token_info()
  local token_data = load_token()
  
  if not token_data then
    vim.notify('No token found', vim.log.levels.INFO)
    return
  end
  
  local info = {
    'GitLab OAuth Token Info:',
    '',
    'Has access token: ' .. (token_data.access_token and 'Yes' or 'No'),
    'Has refresh token: ' .. (token_data.refresh_token and 'Yes' or 'No'),
  }
  
  if token_data.saved_at and token_data.expires_in then
    local current_time = os.time()
    local token_age = current_time - token_data.saved_at
    local time_until_expiry = token_data.expires_in - token_age
    
    if time_until_expiry > 0 then
      local hours = math.floor(time_until_expiry / 3600)
      local minutes = math.floor((time_until_expiry % 3600) / 60)
      table.insert(info, string.format('Expires in: %dh %dm', hours, minutes))
    else
      table.insert(info, 'Status: EXPIRED')
    end
  end
  
  if token_data.token_type then
    table.insert(info, 'Token type: ' .. token_data.token_type)
  end
  
  vim.notify(table.concat(info, '\n'), vim.log.levels.INFO)
end

function M.setup(opts)
  -- Merge user config with defaults
  M.config = vim.tbl_deep_extend('force', M.config, opts or {})

  -- Create commands
  vim.api.nvim_create_user_command('GitLabAuth', M.authenticate, {})
  vim.api.nvim_create_user_command('GitLabLogout', M.logout, {})
  vim.api.nvim_create_user_command('GitLabStart', M.start_lsp, {})
  vim.api.nvim_create_user_command('GitLabTokenInfo', M.token_info, {})
  vim.api.nvim_create_user_command('GitLabRefreshToken', function()
    local token_data = load_token()
    if token_data and token_data.refresh_token then
      local new_token = refresh_access_token(token_data.refresh_token)
      if new_token then
        M.update_lsp_token(new_token.access_token)
      end
    else
      vim.notify('No refresh token available', vim.log.levels.WARN)
    end
  end, {})

  -- Auto-start LSP if token exists
  local token_data = load_token()
  if token_data and token_data.access_token then
    vim.defer_fn(M.start_lsp, 500)
  else
    vim.notify(
      'GitLab LSP: No token found. Run :GitLabAuth to authenticate',
      vim.log.levels.INFO
    )
  end
end

return M
