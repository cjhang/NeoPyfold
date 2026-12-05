if vim.g.loaded_neopyfold then
  return
end
vim.g.loaded_neopyfold = 1

require('neopyfold').setup()
