module example.com/workfixture/ids

go 1.24

require (
	example.com/workfixture/shared v0.0.0
	github.com/google/uuid v1.6.0
)

replace example.com/workfixture/shared => ../shared
